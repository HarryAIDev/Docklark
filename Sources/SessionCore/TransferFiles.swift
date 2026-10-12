import Foundation
import CSafeFiles
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum TransferLimits {
    public static let fileBytes: Int64 = 512 * 1024 * 1024
    public static let batchBytes: Int64 = 2 * 1024 * 1024 * 1024
    public static let fileCount = 256
    public static let packetBytes = 64 * 1024
}
public enum SafeTransferName {
    public static func validate(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 220,
              !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationError("拒绝不安全的远端文件名：不能包含路径、控制字符或超长名称。")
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
        guard url.isFileURL else { throw ConfigurationError("只能上传本机普通文件。") }
        self.url = url; name = url.lastPathComponent
        try SafeTransferName.validate(name)
        var length: Int64 = 0
        let fd = xs_open_read(url.path, &length)
        guard fd >= 0 else { throw fileError("无法打开上传文件（不支持文件夹或符号链接）") }
        guard length <= TransferLimits.fileBytes else {
            close(fd); throw ConfigurationError("单文件暂限 512 MiB，请拆分文件或使用其他经授权的传输方式。")
        }
        size = length; handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    public func read(at offset: Int64, count: Int) throws -> [UInt8] {
        guard offset >= 0, offset <= size, count >= 0, count <= TransferLimits.packetBytes else {
            throw ConfigurationError("上传读取范围无效。")
        }
        try handle.seek(toOffset: UInt64(offset))
        let needed = min(count, Int(size - offset))
        let data = try handle.read(upToCount: needed) ?? Data()
        guard data.count == needed else { throw ConfigurationError("上传文件在传输期间缩短或无法读取，请重新选择稳定的文件。") }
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
        guard directory.isFileURL, size >= 0, size <= TransferLimits.fileBytes else {
            throw ConfigurationError("下载目录或文件大小无效（单文件暂限 512 MiB）。")
        }
        self.directory = directory; self.name = name; expectedSize = size
        temporary = ".xshell-\(UUID().uuidString).part"
        directoryFD = xs_open_directory(directory.path)
        guard directoryFD >= 0 else { throw fileError("无法打开所选下载目录") }
        let fd = xs_create_at(directoryFD, temporary)
        guard fd >= 0 else {
            let error = fileError("无法创建下载临时文件"); close(directoryFD); directoryFD = -1; throw error
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    public func write(_ bytes: [UInt8]) throws {
        guard let handle, !committed, received + Int64(bytes.count) <= expectedSize else {
            throw ConfigurationError("下载数据超出声明大小，或文件已关闭。")
        }
        try handle.write(contentsOf: Data(bytes)); received += Int64(bytes.count)
    }
    @discardableResult
    public func finish() throws -> URL {
        guard let current = handle, received == expectedSize else { throw ConfigurationError("下载文件长度不一致，未保存为最终文件。") }
        try current.synchronize(); try current.close(); handle = nil
        for index in 0...10000 {
            let candidate = SafeTransferName.renamed(name, index: index)
            if xs_publish_at(directoryFD, temporary, candidate) == 0 {
                committed = true
                return directory.appendingPathComponent(candidate)
            }
            guard errno == EEXIST else { throw fileError("无法安全提交下载文件") }
        }
        throw ConfigurationError("目标目录重名文件过多，未覆盖任何文件。")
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
