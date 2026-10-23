import Foundation

public enum SFTPError: Error, LocalizedError, Equatable, Sendable {
    case invalidTarget, invalidPath, invalidPacket, unsupportedVersion, limit, timeout, cancelled
    case unavailable(String), remote(UInt32, String), local(String), collision(String), unsupportedFile(String), changedFile(String)
    public var errorDescription: String? {
        switch self {
        case .invalidTarget: L10n.text("sftp_protocol.invalid_file_transfer_target_open_file_transfer_from_a")
        case .invalidPath: L10n.text("sftp_protocol.invalid_file_name_or_path_names_cannot_be_or")
        case .invalidPacket: L10n.text("sftp_protocol.invalid_sftp_response_the_operation_was_stopped")
        case .unsupportedVersion: L10n.text("sftp_protocol.the_server_does_not_provide_a_supported_sftp_v3")
        case .limit: L10n.text("sftp_protocol.folder_entries_path_depth_or_protocol_response_exceeded_the")
        case .timeout: L10n.text("sftp_protocol.sftp_timed_out_the_terminal_is_unaffected_check_the")
        case .cancelled: L10n.text("sftp_protocol.operation_canceled")
        case .unavailable(let text): L10n.text("sftp_protocol.the_sftp_subsystem_is_unavailable_for_this_ssh_connection", "\(text)")
        case .remote(let code, let text): L10n.text("sftp_protocol.sftp_error", "\(code)", "\(text)")
        case .local(let text): L10n.text("sftp_protocol.local_file_operation_failed", "\(text)")
        case .collision(let path): L10n.text("sftp_protocol.the_destination_already_exists_and_was_not_overwritten_rename", "\(path)")
        case .unsupportedFile(let path): L10n.text("sftp_protocol.only_regular_files_and_folders_are_supported_symbolic_links", "\(path)")
        case .changedFile(let path): L10n.text("sftp_protocol.the_file_changed_during_transfer_the_final_file_was", "\(path)")
        }
    }
    public var isMissing: Bool { if case .remote(2, _) = self { return true }; return false }
}

/// A transfer may only attach to this generation's app-owned master. The failing proxy
/// deliberately disables OpenSSH's fallback to a fresh TCP connection/reauthentication.
public struct SFTPEndpoint: Equatable, Sendable {
    public let generation: UUID
    public let socketPath: String
    public let host: String
    public let port: Int
    public let username: String
    public var label: String { "\(username)@\(host):\(port)" }
    public init(generation: UUID, socketPath: String, host: String, port: Int, username: String) throws {
        let validation = SSHEntryValidation(socketPath: socketPath, host: host, port: port, username: username)
        validation.record(consumer: .sftp, generation: generation)
        guard validation.isValid else { throw SFTPError.invalidTarget }
        self.generation = generation; self.socketPath = socketPath; self.host = host; self.port = port; self.username = username
    }
    public var arguments: [String] {
        ["-F", "/dev/null", "-S", socketPath, "-T", "-s", "-o", "ControlMaster=no",
         "-o", "ControlPersist=no", "-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes",
         "-o", "StrictHostKeyChecking=yes", "-o", "RequestTTY=no", "-o", "ClearAllForwardings=yes",
         "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no",
         "-o", "ConnectTimeout=5", "-o", "ConnectionAttempts=1", "-o", "LogLevel=ERROR",
         "-p", String(port), "-l", username, "--", host, "sftp"]
    }
}

public final class SFTPCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var parent: SFTPCancellation?
    public init() {}
    public func cancel() { lock.withLock { value = true } }
    public var isCancelled: Bool {
        let state = lock.withLock { (value, parent) }
        return state.0 || state.1?.isCancelled == true
    }
    // Worker-owned tokens follow one job at a time; a job never follows a worker.
    func follow(_ parent: SFTPCancellation?) { lock.withLock { self.parent = parent } }
    public func check() throws { if isCancelled { throw SFTPError.cancelled } }
}

public enum SFTPPath {
    public static func validate(_ path: SFTPRemotePath) throws { try path.validate() }
    public static func join(_ directory: SFTPRemotePath, _ name: SFTPName) throws -> SFTPRemotePath { try directory.appending(name) }
    public static func join(_ directory: SFTPRemotePath, _ name: String) throws -> SFTPRemotePath { try directory.appending(name) }
    public static func parent(_ path: SFTPRemotePath) -> SFTPRemotePath { path.parent }
    public static func display(_ path: SFTPRemotePath) -> String { path.display }
    public static func validate(_ path: String) throws {
        guard !path.utf8.contains(0), path.utf8.count <= 16_384 else { throw SFTPError.invalidPath }
    }
    public static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.utf8.contains(0), name.utf8.count <= 255 else { throw SFTPError.invalidPath }
    }
    public static func join(_ directory: String, _ name: String) throws -> String {
        try validateName(name); try validate(directory)
        let path = directory.isEmpty ? name : directory + (directory.hasSuffix("/") ? "" : "/") + name
        try validate(path); return path
    }
    public static func parent(_ path: String) -> String {
        let parts = path.split(separator: "/").dropLast()
        return "/" + parts.joined(separator: "/")
    }
    /// Display only. Keep the original UTF-8 name for all protocol and filesystem operations.
    public static func display(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? UnicodeScalar(0xFFFD)! : $0
        }).prefix(1024))
    }
}

public enum SFTPFileKind: String, Sendable { case file, directory, symbolicLink, other }
public struct SFTPAttributes: Equatable, Sendable {
    public var size: UInt64?
    public var permissions: UInt32?
    public var modified: UInt32?
    public var uid: UInt32?
    public var gid: UInt32?
    public var kind: SFTPFileKind {
        switch (permissions ?? 0) & 0xF000 {
        case 0x8000: .file
        case 0x4000: .directory
        case 0xA000: .symbolicLink
        default: .other
        }
    }
    public init(size: UInt64? = nil, permissions: UInt32? = nil, modified: UInt32? = nil, uid: UInt32? = nil, gid: UInt32? = nil) {
        self.size = size; self.permissions = permissions; self.modified = modified; self.uid = uid; self.gid = gid
    }
}
public struct SFTPEntry: Equatable, Sendable {
    public let rawName: SFTPName
    /// Presentation/local compatibility only. Remote operations must use rawName.
    public var name: String { rawName.utf8 ?? rawName.display }
    public let attributes: SFTPAttributes
    public init(name: String, attributes: SFTPAttributes) { rawName = SFTPName(name); self.attributes = attributes }
    public init(rawName: SFTPName, attributes: SFTPAttributes) { self.rawName = rawName; self.attributes = attributes }
}
public struct SFTPDirectoryListing: Sendable {
    public let path: SFTPRemotePath
    public let entries: [SFTPEntry]
}
public struct SFTPProgress: Sendable {
    public let completedBytes: UInt64
    public let totalBytes: UInt64
    public let currentPath: String
    public let completedFiles: Int
    public let totalFiles: Int
    public let destinationPath: String?
    public init(completedBytes: UInt64, totalBytes: UInt64, currentPath: String, completedFiles: Int, totalFiles: Int,
                destinationPath: String? = nil) {
        self.completedBytes = completedBytes; self.totalBytes = totalBytes; self.currentPath = currentPath
        self.completedFiles = completedFiles; self.totalFiles = totalFiles
        self.destinationPath = destinationPath
    }
    public var fraction: Double {
        if totalBytes == 0 { return totalFiles == 0 ? 0 : min(1, Double(completedFiles) / Double(totalFiles)) }
        return min(1, Double(completedBytes) / Double(totalBytes))
    }
}

// SFTP v3: length-prefixed binary messages. Never parse `ls` output or interpolate shell commands.
enum SFTPWire {
    static let maximumPacket = 1024 * 1024
    static let blockSize = 32 * 1024
    static let maximumEntries = 20_000
    static let maximumDepth = 64
    static func uint32(_ value: UInt32) -> Data { Data((0..<4).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    static func uint64(_ value: UInt64) -> Data { Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    static func string(_ value: Data) -> Data { uint32(UInt32(value.count)) + value }
    static func string(_ value: String) -> Data { string(Data(value.utf8)) }
    static func path(_ value: SFTPRemotePath) throws -> Data { try value.validate(); return string(value.rawBytes) }
    static func path(_ value: String) throws -> Data { try SFTPPath.validate(value); return string(value) }
    static func frame(_ payload: Data) throws -> Data {
        guard !payload.isEmpty, payload.count <= maximumPacket else { throw SFTPError.limit }
        return uint32(UInt32(payload.count)) + payload
    }
}

struct SFTPReader {
    private let bytes: [UInt8]
    private(set) var offset = 0
    var remaining: Int { bytes.count - offset }
    init(_ data: Data) { bytes = Array(data) }
    mutating func byte() throws -> UInt8 {
        guard remaining >= 1 else { throw SFTPError.invalidPacket }
        defer { offset += 1 }; return bytes[offset]
    }
    mutating func uint32() throws -> UInt32 {
        guard remaining >= 4 else { throw SFTPError.invalidPacket }
        var value: UInt32 = 0; for _ in 0..<4 { value = (value << 8) | UInt32(try byte()) }; return value
    }
    mutating func uint64() throws -> UInt64 { (UInt64(try uint32()) << 32) | UInt64(try uint32()) }
    mutating func data(limit: Int = SFTPWire.maximumPacket) throws -> Data {
        let count = Int(try uint32())
        guard count <= limit, count <= remaining else { throw SFTPError.invalidPacket }
        defer { offset += count }; return Data(bytes[offset..<(offset + count)])
    }
    mutating func string(limit: Int = 16_384) throws -> String {
        guard let result = String(data: try data(limit: limit), encoding: .utf8) else { throw SFTPError.invalidPacket }
        return result
    }
    mutating func attributes() throws -> SFTPAttributes {
        let flags = try uint32()
        guard flags & ~UInt32(0x8000000F) == 0 else { throw SFTPError.invalidPacket }
        var result = SFTPAttributes()
        if flags & 1 != 0 { result.size = try uint64() }
        if flags & 2 != 0 { result.uid = try uint32(); result.gid = try uint32() }
        if flags & 4 != 0 { result.permissions = try uint32() }
        if flags & 8 != 0 { _ = try uint32(); result.modified = try uint32() }
        if flags & 0x80000000 != 0 {
            let count = try uint32(); guard count <= 1024 else { throw SFTPError.limit }
            for _ in 0..<count { _ = try data(); _ = try data() }
        }
        return result
    }
    func end() throws { guard remaining == 0 else { throw SFTPError.invalidPacket } }
}
