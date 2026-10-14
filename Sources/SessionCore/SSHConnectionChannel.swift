import Foundation

public enum SSHConnectionChannelError: Error, LocalizedError, Equatable, Sendable {
    case invalidControlDirectory, invalidControlPath, invalidEndpoint
    public var errorDescription: String? {
        switch self {
        case .invalidControlDirectory: "SSH 本地复用目录无效；必须使用应用专用的 /tmp/docklark- 目录。"
        case .invalidControlPath: "SSH 本地复用路径无效或过长；未建立辅助通道，终端登录不受影响。"
        case .invalidEndpoint: "SSH 辅助入口校验失败 [DL-SSH-ENDPOINT]；终端连接不受影响，请通过“帮助 → 导出诊断日志”提供具体校验结果。"
        }
    }
}

/// Immutable metadata only: constructing this value opens no SSH/SFTP/exec channel.
/// Resolve it on demand after authentication, independently of resource-monitor preferences.
public struct SSHConnectionChannel: Equatable, Sendable {
    public let target: RemoteMonitorTarget

    public init(directory: URL, generation: UUID, host: String, port: Int, username: String) throws {
        try self.init(generation: generation, socketPath: Self.socketPath(directory: directory, generation: generation),
                      host: host, port: port, username: username)
    }

    public init(generation: UUID, socketPath: String, host: String, port: Int, username: String) throws {
        guard SSHControlPath.isSafeForMultiplexing(socketPath) else { throw SSHConnectionChannelError.invalidControlPath }
        do {
            target = try RemoteMonitorTarget(generation: generation, socketPath: socketPath,
                                             host: host, port: port, username: username)
        } catch {
            RuntimeLog.shared.record(.error, "ssh", "connection_channel_failed",
                fields: RuntimeLog.detailedErrorFields(error).merging([
                    "generation": generation.uuidString, "stage": "create_monitor_target",
                    "endpoint_validator": SSHEntryValidation.revision]) { _, new in new },
                throttleKey: "channel." + generation.uuidString)
            throw SSHConnectionChannelError.invalidEndpoint
        }
        RuntimeLog.shared.debug("ssh", "connection_channel_ready",
            fields: ["generation": generation.uuidString, "endpoint_validator": SSHEntryValidation.revision])
    }

    public static func socketPath(directory: URL, generation: UUID) throws -> String {
        guard directory.isFileURL else { throw SSHConnectionChannelError.invalidControlDirectory }
        return try socketPath(directoryPath: directory.path, generation: generation)
    }

    public static func socketPath(directoryPath: String, generation: UUID) throws -> String {
        var parent = directoryPath
        // Normalize only the known Darwin alias, never arbitrary server-supplied paths.
        if parent.hasPrefix("/private/tmp/") { parent.removeFirst("/private".count) }
        while parent.hasSuffix("/") { parent.removeLast() }
        let path = parent + "/m-" + generationToken(generation)
        // Leave space for /private as well as OpenSSH's random bind suffix and NUL.
        guard SSHControlPath.isSafeForMultiplexing(path),
              path.utf8.count + "/private".utf8.count <= SSHControlPath.maximumPathBytes else {
            throw SSHConnectionChannelError.invalidControlPath
        }
        return path
    }

    /// Base32 encodes all 128 UUID bits in 26 ASCII characters; no prefix truncation.
    static func generationToken(_ generation: UUID) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var uuid = generation.uuid
        let bytes = withUnsafeBytes(of: &uuid) { Array($0) }
        var buffer: UInt32 = 0, bits = 0, result: [UInt8] = []
        for byte in bytes {
            buffer = (buffer << 8) | UInt32(byte); bits += 8
            while bits >= 5 {
                bits -= 5; result.append(alphabet[Int((buffer >> bits) & 31)])
            }
        }
        if bits > 0 { result.append(alphabet[Int((buffer << (5 - bits)) & 31)]) }
        return String(decoding: result, as: UTF8.self)
    }

    public var masterOptions: [String] { RemoteMetricsCommand.masterOptions(socketPath: target.socketPath) }
    public func authenticatedTarget(isConnected: Bool, generation: UUID) -> RemoteMonitorTarget? {
        isConnected && generation == target.generation ? target : nil
    }
}
