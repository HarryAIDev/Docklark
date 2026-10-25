import Foundation

public enum SSHReconnectPolicy {
    public static func delay(after attempts: Int) -> Int? { (0..<3).contains(attempts) ? [2, 5, 10][attempts] : nil }
    /// Diagnostics may stop retries; they never authenticate a host or authorize input.
    public static func requiresUserAction(_ text: String) -> Bool {
        let text = text.lowercased()
        return ["permission denied", "authentication failed", "host key verification failed", "remote host identification has changed",
                "too many authentication failures", "password:", "passphrase", "verification code", "one-time", "验证码"].contains { text.contains($0) }
    }
}

/// Structured SSH settings only. Never accept arbitrary -o options or shell fragments.
public struct ConnectionOptions: Codable, Equatable, Sendable {
    public var connectTimeout: Int? = nil
    public var keepAliveInterval: Int? = nil
    public var keepAliveCount: Int? = nil
    public var compression: Bool? = nil
    public var forwards: [SSHPortForward]? = nil
    public init() {}
    public func validate() throws {
        guard (1...300).contains(connectTimeout ?? 15), (0...3600).contains(keepAliveInterval ?? 30),
              (1...20).contains(keepAliveCount ?? 3) else {
            throw ConfigurationError(L10n.text("connection_options.connection_timeout_must_be_1_300_seconds_keepalive_interval"))
        }
        let values = forwards ?? []
        guard values.count <= 32 else { throw ConfigurationError(L10n.text("connection_options.each_connection_supports_up_to_32_port_forwarding_rules")) }
        try values.forEach { try $0.validate() }
        let identities = values.compactMap(\.id)
        guard Set(identities).count == identities.count else { throw ConfigurationError("重复的转发规则 ID / Duplicate forwarding IDs") }
        let listeners = values.map { "\($0.kind == .remote ? "remote" : "local"):\($0.listenPort)" }
        guard Set(listeners).count == listeners.count else { throw ConfigurationError(L10n.text("connection_options.port_forwarding_rules_contain_conflicting_listening_ports")) }
    }
}

public struct SSHPortForward: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case local, remote, dynamic
        public var title: String {
            switch self { case .local: L10n.text("connection_options.local_forwarding"); case .remote: L10n.text("connection_options.remote_forwarding"); case .dynamic: L10n.text("connection_options.dynamic_socks") }
        }
        public var flag: String {
            switch self { case .local: "-L"; case .remote: "-R"; case .dynamic: "-D" }
        }
    }
    public var id: UUID? = nil
    public var name: String? = nil
    public var startWithSession: Bool? = nil
    public var startsAutomatically: Bool { startWithSession ?? true }
    public var stableID: String { id?.uuidString ?? "\(kind.rawValue):\(listenPort):\(destinationHost):\(destinationPort)" }
    public var kind: Kind
    public var listenPort: Int
    public var destinationHost: String
    public var destinationPort: Int
    public init(kind: Kind, listenPort: Int, destinationHost: String = "localhost", destinationPort: Int = 22) {
        self.kind = kind; self.listenPort = listenPort
        self.destinationHost = destinationHost; self.destinationPort = destinationPort
    }
    public func validate() throws {
        if let name { try validateLabel(name.isEmpty ? "Forward" : name, field: "Forward") }
        guard (1024...65535).contains(listenPort) else { throw ConfigurationError(L10n.text("connection_options.the_listening_port_must_be_between_1024_and_65535")) }
        if kind != .dynamic {
            _ = try SSHLaunchConfiguration(host: destinationHost, port: String(destinationPort), username: "validation")
            guard destinationHost == destinationHost.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw ConfigurationError(L10n.text("connection_options.the_destination_host_cannot_contain_leading_or_trailing_spaces"))
            }
        }
    }
    /// Bind to loopback by default: no accidental public proxy/database listener.
    public var specification: String {
        let listener = "127.0.0.1:\(listenPort)"
        guard kind != .dynamic else { return listener }
        let host = destinationHost.contains(":") ? "[\(destinationHost)]" : destinationHost
        return "\(listener):\(host):\(destinationPort)"
    }
}
