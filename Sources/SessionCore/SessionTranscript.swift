import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A transcript is user-enabled terminal output, separate from metadata-only RuntimeLog.
/// All disk work is serialized off the UI actor; file names never contain commands or endpoints.
public actor SessionTranscript {
    public static let fileLimit = 10 * 1024 * 1024
    public static let totalLimit = 500 * 1024 * 1024
    public let directory: URL
    private let identifier: UUID
    private let fileLimit: Int
    private let totalLimit: Int
    private var fd: Int32 = -1
    private var size = 0
    private var paused = true
    private var timestamps = true
    private var generation: UUID?
    public init(directory: URL, identifier: UUID = UUID(), fileLimit: Int = SessionTranscript.fileLimit, totalLimit: Int = SessionTranscript.totalLimit) {
        self.directory = directory; self.identifier = identifier
        self.fileLimit = max(128, fileLimit); self.totalLimit = max(128, totalLimit)
    }
    deinit { if fd >= 0 { close(fd) } }
    public func start(generation: UUID, timestamps: Bool = true) throws {
        self.generation = generation; self.timestamps = timestamps
        try prepareDirectory(); try openFile(); paused = false
    }
    public func pause() { paused = true }
    public func stop() { paused = true; generation = nil; if fd >= 0 { close(fd); fd = -1 } }
    public func write(_ event: TerminalTextEvent) throws {
        try write([event])
    }
    public func write(_ events: [TerminalTextEvent]) throws {
        guard !paused else { return }
        let data = events.filter { $0.completeLine && $0.generation == generation }.map { event in
            Data(((timestamps ? "[\(event.date.formatted(.iso8601))] " : "") + event.text + "\n").utf8)
        }
        guard !data.isEmpty else { return }
        guard try totalBytes() + data.reduce(0, { $0 + $1.count }) <= totalLimit else { paused = true; throw ConfigurationError("会话日志达到总容量上限，请清理后继续 / Transcript storage limit reached; clean up before resuming") }
        for line in data { try writeData(line) }
    }
    private func writeData(_ data: Data) throws {
        if size > 0, size + data.count > fileLimit { try rotate() }
        try openFile()
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = systemWrite(fd, base.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { paused = true; throw ConfigurationError("会话日志写入失败 / Transcript write failed") }
                offset += count
            }
        }
        size += data.count
    }
    private var url: URL { directory.appendingPathComponent(identifier.uuidString + ".log") }
    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw ConfigurationError("会话日志目录不安全 / Unsafe transcript directory") }
    }
    private func openFile() throws {
        guard fd < 0 else { return }
        let value = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        var info = stat()
        guard value >= 0 else { throw ConfigurationError("无法打开会话日志 / Cannot open transcript") }
        guard fstat(value, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(value); throw ConfigurationError("会话日志文件不安全 / Unsafe transcript file")
        }
        fd = value; size = Int(info.st_size)
    }
    private func totalBytes() throws -> Int {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            .reduce(0) { result, url in
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                return result + (values.isRegularFile == true && values.isSymbolicLink != true ? values.fileSize ?? 0 : 0)
            }
    }
    private func rotate() throws {
        if fd >= 0 { close(fd); fd = -1 }
        let manager = FileManager.default
        for index in stride(from: 4, through: 1, by: -1) {
            let destination = directory.appendingPathComponent(identifier.uuidString + ".\(index).log")
            if index == 4, manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            let source = index == 1 ? url : directory.appendingPathComponent(identifier.uuidString + ".\(index - 1).log")
            if manager.fileExists(atPath: source.path) { try manager.moveItem(at: source, to: destination) }
        }
        size = 0; try openFile()
    }
}

private func systemWrite(_ fd: Int32, _ pointer: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
    Darwin.write(fd, pointer, count)
    #else
    Glibc.write(fd, pointer, count)
    #endif
}
