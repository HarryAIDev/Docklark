import Foundation
import CSafeFiles
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum TransferLimits {
    // ZMODEM positions are unsigned 32-bit values, including ZEOF.
    public static let fileBytes = Int64(UInt32.max)
    public static let batchBytes: Int64 = 10 * 1024 * 1024 * 1024
    public static let fileCount = 256
    public static let packetBytes = 64 * 1024
}
public enum SafeTransferName {
    public static func validate(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 220,
              !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationError(L10n.text("transfer_files.unsafe_remote_file_name_rejected_names_cannot_include_paths"))
        }
    }
    public static func renamed(_ name: String, index: Int) -> String {
        guard index > 0 else { return name }
        let url = URL(fileURLWithPath: name), ext = url.pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        return ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
    }
}
private func fileError(_ context: String) -> ConfigurationError {
    let code = errno
    return ConfigurationError("\(context)：\(String(cString: strerror(code)))")
}

/// A user-selected regular file is opened once, without following a terminal symlink.
public final class UploadFile {
    public let url: URL
    public let name: String
    public let size: Int64
    private let handle: FileHandle
    public init(url: URL) throws {
        guard url.isFileURL else { throw ConfigurationError(L10n.text("transfer_files.only_regular_local_files_can_be_uploaded")) }
        self.url = url; name = url.lastPathComponent
        try SafeTransferName.validate(name)
        var length: Int64 = 0
        let fd = xs_open_read(url.path, &length)
        guard fd >= 0 else { throw fileError(L10n.text("transfer_files.unable_to_open_upload_file_folders_and_symbolic_links")) }
        guard length <= TransferLimits.fileBytes else {
            close(fd); throw ConfigurationError(L10n.text("transfer_files.zmodem_file_size_limit"))
        }
        size = length; handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    public func read(at offset: Int64, count: Int) throws -> [UInt8] {
        guard offset >= 0, offset <= size, count >= 0, count <= TransferLimits.packetBytes else {
            throw ConfigurationError(L10n.text("transfer_files.invalid_upload_read_range"))
        }
        try handle.seek(toOffset: UInt64(offset))
        let needed = min(count, Int(size - offset))
        let data = try handle.read(upToCount: needed) ?? Data()
        guard data.count == needed else { throw ConfigurationError(L10n.text("transfer_files.the_upload_file_became_shorter_or_unreadable_during_transfer")) }
        return Array(data)
    }
}

/// Pin the selected directory with a descriptor; use an exclusive private temporary file.
/// Untrusted peers cannot select paths, traverse symlinks, or overwrite existing files.
public final class DownloadFile {
    public let name: String
    public let expectedSize: Int64
    public private(set) var received: Int64 = 0
    private let directory: URL
    private var directoryFD: Int32
    private let temporary: String
    private var handle: FileHandle?
    private var committed = false
    public init(directory: URL, name: String, size: Int64) throws {
        try SafeTransferName.validate(name)
        guard directory.isFileURL, size >= 0 else {
            throw ConfigurationError(L10n.text("transfer_files.invalid_download_folder_or_file_size"))
        }
        guard size <= TransferLimits.fileBytes else { throw ConfigurationError(L10n.text("transfer_files.zmodem_file_size_limit")) }
        self.directory = directory; self.name = name; expectedSize = size
        temporary = ".docklark-\(UUID().uuidString).part"
        directoryFD = xs_open_directory(directory.path)
        guard directoryFD >= 0 else { throw fileError(L10n.text("transfer_files.unable_to_open_the_selected_download_folder")) }
        let fd = xs_create_at(directoryFD, temporary)
        guard fd >= 0 else {
            let error = fileError(L10n.text("transfer_files.unable_to_create_temporary_download_file")); close(directoryFD); directoryFD = -1; throw error
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    public func write(_ bytes: [UInt8]) throws {
        guard let handle, !committed, received + Int64(bytes.count) <= expectedSize else {
            throw ConfigurationError(L10n.text("transfer_files.download_data_exceeds_the_declared_size_or_the_file"))
        }
        try handle.write(contentsOf: Data(bytes)); received += Int64(bytes.count)
    }
    @discardableResult
    public func finish() throws -> URL {
        guard let current = handle, received == expectedSize else { throw ConfigurationError(L10n.text("transfer_files.the_downloaded_file_size_does_not_match_the_final")) }
        try current.synchronize(); try current.close(); handle = nil
        for index in 0...10000 {
            let candidate = SafeTransferName.renamed(name, index: index)
            if xs_publish_at(directoryFD, temporary, candidate) == 0 {
                committed = true
                return directory.appendingPathComponent(candidate)
            }
            guard errno == EEXIST else { throw fileError(L10n.text("transfer_files.unable_to_safely_finalize_downloaded_file")) }
        }
        throw ConfigurationError(L10n.text("transfer_files.too_many_files_with_the_same_name_in_the"))
    }
    public func cancel() {
        try? handle?.close(); handle = nil
        if !committed, directoryFD >= 0 { _ = xs_unlink_at(directoryFD, temporary) }
    }
    deinit {
        cancel()
        if directoryFD >= 0 { close(directoryFD) }
    }
}
