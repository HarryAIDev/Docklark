import Foundation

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
            throw ConfigurationError("连接超时须为 1～300 秒，保活间隔为 0～3600 秒，保活失败次数为 1～20。")
        }
        let values = forwards ?? []
        guard values.count <= 32 else { throw ConfigurationError("每个连接最多配置 32 条端口转发。") }
        try values.forEach { try $0.validate() }
        let listeners = values.map { "\($0.kind == .remote ? "remote" : "local"):\($0.listenPort)" }
        guard Set(listeners).count == listeners.count else { throw ConfigurationError("端口转发包含冲突的监听端口。") }
    }
}

public struct SSHPortForward: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case local, remote, dynamic
        public var title: String {
            switch self { case .local: "本地转发"; case .remote: "远程转发"; case .dynamic: "动态 SOCKS" }
        }
        public var flag: String {
            switch self { case .local: "-L"; case .remote: "-R"; case .dynamic: "-D" }
        }
    }
    public var kind: Kind
    public var listenPort: Int
    public var destinationHost: String
    public var destinationPort: Int
    public init(kind: Kind, listenPort: Int, destinationHost: String = "localhost", destinationPort: Int = 22) {
        self.kind = kind; self.listenPort = listenPort
        self.destinationHost = destinationHost; self.destinationPort = destinationPort
    }
    public func validate() throws {
        guard (1024...65535).contains(listenPort) else { throw ConfigurationError("转发监听端口须为 1024～65535。") }
        if kind != .dynamic {
            _ = try SSHLaunchConfiguration(host: destinationHost, port: String(destinationPort), username: "validation")
            guard destinationHost == destinationHost.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw ConfigurationError("转发目标主机不能含有首尾空格。")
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
