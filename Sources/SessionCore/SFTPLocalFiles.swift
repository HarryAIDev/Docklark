import Foundation
import CSafeFiles
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private func sftpLocalError(_ context: String) -> SFTPError {
    .local(context + "：" + String(cString: strerror(errno)))
}
private func sftpAttributes(_ info: stat) -> SFTPAttributes {
    #if canImport(Darwin)
    let modified = info.st_mtimespec.tv_sec
    #else
    let modified = info.st_mtim.tv_sec
    #endif
    return SFTPAttributes(size: UInt64(max(0, info.st_size)), permissions: UInt32(info.st_mode),
                          modified: UInt32(clamping: modified), uid: UInt32(info.st_uid), gid: UInt32(info.st_gid))
}

/// Every untrusted child name is opened relative to an already-pinned directory.
/// Symlink swaps cannot redirect a download outside the chosen directory tree.
final class SFTPLocalDirectory {
    let url: URL
    let descriptor: Int32
    init(url: URL) throws {
        guard url.isFileURL else { throw SFTPError.invalidPath }
        self.url = url; descriptor = xs_open_directory(url.path)
        guard descriptor >= 0 else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_open_folder")) }
    }
    private init(url: URL, descriptor: Int32) { self.url = url; self.descriptor = descriptor }
    deinit { sftpCloseDescriptor(descriptor) }
    func attributes(_ name: String) throws -> SFTPAttributes {
        try SFTPPath.validateName(name)
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_read_file_attributes")) }
        return sftpAttributes(info)
    }
    func requireAbsent(_ name: String) throws {
        try SFTPPath.validateName(name)
        var info = stat()
        if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw SFTPError.collision(SFTPPath.display(name)) }
        guard errno == ENOENT else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_inspect_destination_file")) }
    }
    func openDirectory(_ name: String) throws -> SFTPLocalDirectory {
        try SFTPPath.validateName(name)
        let fd = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_open_subfolder_symbolic_links_are_not_followed")) }
        return SFTPLocalDirectory(url: url.appendingPathComponent(name, isDirectory: true), descriptor: fd)
    }
    func walk(_ components: [String]) throws -> SFTPLocalDirectory {
        var current = self
        for component in components { current = try current.openDirectory(component) }
        return current
    }
    @discardableResult
    func makeDirectory(_ name: String) throws -> SFTPLocalDirectory {
        try requireAbsent(name)
        guard mkdirat(descriptor, name, 0o700) == 0 else {
            if errno == EEXIST { throw SFTPError.collision(SFTPPath.display(name)) }
            throw sftpLocalError(L10n.text("sftp_local_files.unable_to_create_folder"))
        }
        return try openDirectory(name)
    }
    func entries() throws -> [SFTPEntry] {
        // A new open-file description avoids shared readdir offsets across successive refreshes.
        let fd = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_read_folder")) }
        guard let directory = fdopendir(fd) else { sftpCloseDescriptor(fd); throw sftpLocalError(L10n.text("sftp_local_files.unable_to_read_folder")) }
        defer { closedir(directory) }
        var result: [SFTPEntry] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw sftpLocalError(L10n.text("sftp_local_files.failed_to_read_folder")) }; break
            }
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingCString: $0) }
            }
            guard let name else { throw SFTPError.invalidPath }
            if name == "." || name == ".." { continue }
            guard result.count < SFTPWire.maximumEntries else { throw SFTPError.limit }
            result.append(SFTPEntry(name: name, attributes: try attributes(name)))
        }
        return result
    }
    func openFile(_ name: String) throws -> SFTPLocalReadFile {
        try SFTPPath.validateName(name)
        let fd = openat(descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_open_upload_file")) }
        return try SFTPLocalReadFile(descriptor: fd, name: name)
    }
    func remove(_ name: String, isDirectory: Bool) throws {
        try SFTPPath.validateName(name)
        guard unlinkat(descriptor, name, isDirectory ? AT_REMOVEDIR : 0) == 0 else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_delete_the_folder_must_be_empty")) }
    }
    func rename(_ name: String, to newName: String) throws {
        try SFTPPath.validateName(name); try requireAbsent(newName)
        // On macOS xs_publish_at uses renameatx_np(RENAME_EXCL), for files and directories.
        guard xs_publish_at(descriptor, name, newName) == 0 else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_rename_the_destination_was_not_overwritten")) }
    }
}

final class SFTPLocalReadFile {
    let size: UInt64
    private let handle: FileHandle
    private let initial: SFTPAttributes
    private let modifiedNanoseconds: Int
    private let changedSeconds: Int
    private let changedNanoseconds: Int
    private let name: String
    init(descriptor: Int32, name: String) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size >= 0 else {
            sftpCloseDescriptor(descriptor); throw SFTPError.unsupportedFile(SFTPPath.display(name))
        }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        initial = sftpAttributes(info); size = UInt64(info.st_size); self.name = name
        #if canImport(Darwin)
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec; changedNanoseconds = info.st_ctimespec.tv_nsec
        #else
        modifiedNanoseconds = info.st_mtim.tv_nsec
        changedSeconds = info.st_ctim.tv_sec; changedNanoseconds = info.st_ctim.tv_nsec
        #endif
    }
    func read(offset: UInt64, count: Int) throws -> Data {
        guard offset <= size, (1...SFTPWire.blockSize).contains(count) else { throw SFTPError.limit }
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else { throw SFTPError.changedFile(SFTPPath.display(name)) }; return data
    }
    func checkUnchanged() throws {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, sftpAttributes(info) == initial else { throw SFTPError.changedFile(SFTPPath.display(name)) }
        #if canImport(Darwin)
        let unchanged = info.st_mtimespec.tv_nsec == modifiedNanoseconds && info.st_ctimespec.tv_sec == changedSeconds && info.st_ctimespec.tv_nsec == changedNanoseconds
        #else
        let unchanged = info.st_mtim.tv_nsec == modifiedNanoseconds && info.st_ctim.tv_sec == changedSeconds && info.st_ctim.tv_nsec == changedNanoseconds
        #endif
        guard unchanged else { throw SFTPError.changedFile(SFTPPath.display(name)) }
    }
}

final class SFTPLocalDownload {
    private let directory: SFTPLocalDirectory
    private let name: String
    private let converted: Bool
    private let temporary = ".docklark-\(UUID().uuidString).part"
    private var handle: FileHandle?
    private var committed = false
    init(directory: SFTPLocalDirectory, name: String, allowExisting: Bool = false, converted: Bool = false) throws {
        try SFTPPath.validateName(name)
        if !allowExisting { try directory.requireAbsent(name) }
        self.directory = directory; self.name = name; self.converted = converted
        let fd = xs_create_at(directory.descriptor, temporary)
        guard fd >= 0 else { throw sftpLocalError(L10n.text("sftp_local_files.unable_to_create_download_staging_file")) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    func write(_ data: Data) throws {
        guard let handle else { throw SFTPError.local(L10n.text("sftp_local_files.the_download_file_is_already_closed")) }
        try handle.write(contentsOf: data)
    }
    func finish() throws {
        try closeStagingFile()
        try publish(name)
    }
    func finishChoosingName(cancellation: SFTPCancellation, reserve: (String) -> Bool) throws -> String {
        try closeStagingFile()
        return try SFTPCopyName.available(name, directory: false, converted: converted, cancellation: cancellation) { candidate in
            let path = directory.url.appendingPathComponent(candidate).path
            guard reserve(path) else { throw SFTPError.collision(SFTPPath.display(candidate)) }
            try publish(candidate)
            return path
        }
    }
    private func closeStagingFile() throws {
        guard let handle else { throw SFTPError.local(L10n.text("sftp_local_files.the_download_file_is_already_closed")) }
        try handle.synchronize(); try handle.close(); self.handle = nil
    }
    private func publish(_ name: String) throws {
        guard xs_publish_at(directory.descriptor, temporary, name) == 0 else {
            if errno == EEXIST { throw SFTPError.collision(SFTPPath.display(name)) }
            throw sftpLocalError(L10n.text("sftp_local_files.unable_to_publish_downloaded_file"))
        }
        committed = true
    }
    deinit {
        try? handle?.close()
        if !committed { _ = xs_unlink_at(directory.descriptor, temporary) }
    }
}

public enum SFTPLocalBrowser {
    public static func list(_ directory: URL) throws -> [SFTPEntry] { try SFTPLocalDirectory(url: directory).entries() }
    public static func makeDirectory(_ name: String, in directory: URL) throws { _ = try SFTPLocalDirectory(url: directory).makeDirectory(name) }
    public static func rename(_ name: String, to newName: String, in directory: URL) throws {
        try SFTPLocalDirectory(url: directory).rename(name, to: newName)
    }
    public static func remove(_ name: String, isDirectory: Bool, in directory: URL) throws {
        try SFTPLocalDirectory(url: directory).remove(name, isDirectory: isDirectory)
    }
}
