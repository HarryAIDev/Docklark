import Foundation

/// Connection metadata, not a resource-monitor preference or a terminal-output inference.
/// Build it once before launching SSH and keep it for exactly one authenticated generation.
public struct SSHConnectionChannel: Equatable, Sendable {
    public let target: RemoteMonitorTarget

    public init(directory: URL, generation: UUID, host: String, port: Int, username: String) throws {
        let path = try Self.socketPath(directory: directory, generation: generation)
        target = try RemoteMonitorTarget(generation: generation, socketPath: path,
                                         host: host, port: port, username: username)
    }

    public static func socketPath(directory: URL, generation: UUID) throws -> String {
        guard directory.isFileURL else { throw ResourceMonitorError.invalidTarget }
        var parent = directory.path
        // /tmp is the app's deliberately short Darwin alias. Accept its canonical spelling
        // only here, before validation, not arbitrary paths or symlinks supplied by a server.
        if parent.hasPrefix("/private/tmp/") { parent.removeFirst("/private".count) }
        while parent.hasSuffix("/") { parent.removeLast() }
        // Preserve all 128 UUID bits. Avoid filesystem-aware URL appending and its aliases.
        let path = parent + "/m-" + generation.uuidString.replacingOccurrences(of: "-", with: "")
        guard SSHControlPath.isSafeForMultiplexing(path) else { throw ResourceMonitorError.invalidTarget }
        return path
    }

    public var masterOptions: [String] { RemoteMetricsCommand.masterOptions(socketPath: target.socketPath) }
    public func authenticatedTarget(isConnected: Bool, generation: UUID) -> RemoteMonitorTarget? {
        isConnected && generation == target.generation ? target : nil
    }
}
