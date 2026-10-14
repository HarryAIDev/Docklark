import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Structured operational metadata only. Never pass terminal bytes, commands, credentials,
/// filenames, environment dictionaries or server-provided text to this logger.
/// All mutable state and file access are serialized by lock; normal writes never throw to callers.
public final class RuntimeLog: @unchecked Sendable {
    public static let shared = RuntimeLog()
    public enum Level: String, Sendable { case info, warning, error }
    private let lock = NSLock()
    private var directory: URL?
    private var directoryFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var failure: String?
    private var repeats: [String: (time: TimeInterval, count: Int)] = [:]
    private let maximumBytes: Int
    private let archives: Int
    private let formatter = ISO8601DateFormatter()
    private let runID = UUID().uuidString

    public init(maximumBytes: Int = 2 * 1024 * 1024, archives: Int = 4) {
        self.maximumBytes = max(4096, min(maximumBytes, 8 * 1024 * 1024))
        self.archives = max(1, min(archives, 8))
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }
    public var directoryURL: URL? { lock.lock(); defer { lock.unlock() }; return directory }
    public var lastError: String? { lock.lock(); defer { lock.unlock() }; return failure }

    public func start(directory: URL) throws {
        lock.lock(); defer { lock.unlock() }
        guard directoryFD < 0 else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Self.systemError() }
        var owned = false
        defer { if !owned { Self.closeFD(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { throw Self.unsafeFile() }
        guard fchmod(fd, 0o700) == 0 else { throw Self.systemError() }
        let lease = try Self.openPrivateFile(directory: fd, name: ".runtime.lock", flags: O_RDWR | O_CREAT)
        guard flock(lease, LOCK_EX | LOCK_NB) == 0 else {
            let error = Self.systemError(); Self.closeFD(lease); throw error
        }
        directoryFD = fd; lockFD = lease; self.directory = directory; failure = nil; owned = true
    }
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        Self.closeFD(lockFD); Self.closeFD(directoryFD)
        lockFD = -1; directoryFD = -1
    }
    deinit { Self.closeFD(lockFD); Self.closeFD(directoryFD) }

    /// Repeated identical polling failures are summarized, rather than written every five seconds.
    public func record(_ level: Level = .info, _ category: String, _ event: String,
                       fields: [String: String] = [:], throttleKey: String? = nil,
                       interval: TimeInterval = 60) {
        lock.lock(); defer { lock.unlock() }
        guard directoryFD >= 0 else { return }
        var fields = fields
        if let key = throttleKey {
            let now = ProcessInfo.processInfo.systemUptime
            if let previous = repeats[key], now - previous.time < interval {
                repeats[key] = (previous.time, previous.count + 1); return
            }
            if let previous = repeats[key], previous.count > 0 { fields["suppressed"] = String(previous.count) }
            if repeats.count >= 1024 { repeats.removeAll() }
            repeats[key] = (now, 0)
        }
        let sensitive = ["password", "passphrase", "secret", "token", "authorization", "private_key",
                         "command", "payload", "environment", "stdout", "stderr", "username", "hostname"]
        var safe: [String: String] = [:]
        for key in fields.keys.sorted().prefix(24) {
            let name = String(key.prefix(64))
            safe[name] = sensitive.contains(where: { name.lowercased().contains($0) })
                ? "<redacted>" : String(fields[key, default: ""].prefix(256))
        }
        var entry: [String: Any] = ["time": formatter.string(from: Date()), "run": runID,
            "level": level.rawValue, "category": String(category.prefix(64)),
            "event": String(event.prefix(96)), "fields": safe]
        do {
            var data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            if data.count + 1 > min(maximumBytes, 16_384) {
                entry["fields"] = ["omitted": "record_size_limit"]
                data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            }
            data.append(10)
            try append(data)
            failure = nil
        } catch { failure = Self.errorSummary(error) }
    }
    public static func errorFields(_ error: Error) -> [String: String] {
        let error = error as NSError
        // No localizedDescription/userInfo: these may include paths, credentials or remote output.
        return ["error_domain": error.domain, "error_code": String(error.code)]
    }
    /// Classify bounded OpenSSH stderr without persisting untrusted banners or echoed secrets.
    public static func sshDiagnostic(_ bytes: Data) -> String {
        let text = String(decoding: bytes.prefix(8192), as: UTF8.self).lowercased()
        let rules = [("subsystem request failed", "sftp_subsystem_rejected"),
                     ("administratively prohibited", "channel_prohibited"),
                     ("session open refused", "channel_refused"),
                     ("permission denied", "permission_denied"),
                     ("no such file or directory", "path_missing"),
                     ("connection refused", "connection_refused"),
                     ("controlpath too long", "control_path_too_long"),
                     ("too long for unix domain socket", "control_path_too_long"),
                     ("host key verification failed", "host_key_rejected"),
                     ("bad configuration option", "ssh_option_rejected"),
                     ("connection timed out", "connection_timeout"),
                     ("connection closed", "connection_closed"),
                     ("broken pipe", "broken_pipe"), ("mux_client", "multiplexing_failed")]
        let matches = rules.filter { text.contains($0.0) }.map { $0.1 }
        return matches.isEmpty ? (bytes.isEmpty ? "empty" : "unclassified") : matches.joined(separator: ",")
    }

    public func snapshot() throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard directoryFD >= 0 else { throw Self.unsafeFile() }
        var result = Data("Docklark diagnostics v1\nNo terminal content, commands, credentials or raw SSH stderr are collected.\n".utf8)
        for index in stride(from: archives, through: 0, by: -1) {
            let name = fileName(index)
            let fd = openat(directoryFD, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0 { if errno == ENOENT { continue }; throw Self.systemError() }
            defer { Self.closeFD(fd) }
            try Self.checkPrivateFile(fd)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_size <= off_t(maximumBytes) else { throw Self.unsafeFile() }
            result.append(Data("\n--- \(name) ---\n".utf8))
            var buffer = [UInt8](repeating: 0, count: 8192), remaining = maximumBytes
            while remaining > 0 {
                let count = read(fd, &buffer, min(buffer.count, remaining))
                if count < 0 { if errno == EINTR { continue }; throw Self.systemError() }
                if count == 0 { break }
                result.append(contentsOf: buffer.prefix(count)); remaining -= count
            }
        }
        if let failure { result.append(Data("\nlog_storage_error: \(failure)\n".utf8)) }
        return result
    }
    /// Export only managed runtime logs, not catalog.json, keys, terminal history or crash dumps.
    public func export(to destination: URL) throws {
        guard destination.isFileURL,
              destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path !=
                directoryURL?.resolvingSymlinksInPath().standardizedFileURL.path else { throw Self.unsafeFile() }
        let data = try snapshot()
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".docklark-export-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Self.systemError() }
        defer { Self.closeFD(fd); _ = unlink(temporary.path) }
        try Self.writeAll(data, to: fd)
        guard fsync(fd) == 0, rename(temporary.path, destination.path) == 0 else { throw Self.systemError() }
    }
    private func fileName(_ index: Int) -> String { index == 0 ? "runtime.log" : "runtime.\(index).log" }
    private func append(_ data: Data) throws {
        var fd = try Self.openPrivateFile(directory: directoryFD, name: fileName(0), flags: O_WRONLY | O_CREAT | O_APPEND)
        defer { Self.closeFD(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.systemError() }
        if info.st_size > off_t(maximumBytes - data.count) {
            Self.closeFD(fd); fd = -1
            if unlinkat(directoryFD, fileName(archives), 0) != 0, errno != ENOENT { throw Self.systemError() }
            for index in stride(from: archives - 1, through: 0, by: -1) {
                if renameat(directoryFD, fileName(index), directoryFD, fileName(index + 1)) != 0, errno != ENOENT {
                    throw Self.systemError()
                }
            }
            fd = try Self.openPrivateFile(directory: directoryFD, name: fileName(0), flags: O_WRONLY | O_CREAT | O_APPEND)
        }
        try Self.writeAll(data, to: fd)
    }
    private static func checkPrivateFile(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw unsafeFile() }
    }
    private static func openPrivateFile(directory: Int32, name: String, flags: Int32) throws -> Int32 {
        let fd = openat(directory, name, flags | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw systemError() }
        do { try checkPrivateFile(fd); guard fchmod(fd, 0o600) == 0 else { throw systemError() }; return fd }
        catch { closeFD(fd); throw error }
    }
    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 { if errno == EINTR { continue }; throw systemError() }
                guard count > 0 else { throw unsafeFile() }; offset += count
            }
        }
    }
    private static func systemError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    private static func unsafeFile() -> NSError { NSError(domain: "Docklark.RuntimeLog", code: 1) }
    private static func errorSummary(_ error: Error) -> String { let value = error as NSError; return "\(value.domain):\(value.code)" }
    private static func closeFD(_ fd: Int32) {
        guard fd >= 0 else { return }
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.close(fd)
        #endif
    }
}
