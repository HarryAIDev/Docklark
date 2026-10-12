import Foundation

public struct ConfigurationError: LocalizedError, Equatable, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/// Contains connection parameters only: never a password, passphrase or OTP.
public struct SSHLaunchConfiguration: Equatable, Sendable {
    public let host: String
    public let port: Int
    public let username: String
    public let identityFile: String?
    public let executable = "/usr/bin/ssh"

    public init(host: String, port: String, username: String, identityFile: String = "") throws {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostChars = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:%")
        guard !host.isEmpty, host.utf8.count <= 253, !host.hasPrefix("-"),
              (!host.contains(":") || host.filter({ $0 == ":" }).count >= 2),
              host.unicodeScalars.allSatisfy({ hostChars.contains($0) }) else {
            throw ConfigurationError("主机请填写 IP 或 ASCII 域名，不要包含 ssh://、端口、空格或命令。IPv6 不加方括号。")
        }
        guard !username.isEmpty, username.utf8.count <= 256, !username.hasPrefix("-"),
              username.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0) &&
                  !CharacterSet.whitespacesAndNewlines.contains($0)
              }) else {
            throw ConfigurationError("请填写有效的 SSH 用户名，不能包含空格、控制字符或以 - 开头。")
        }
        guard !portText.isEmpty, portText.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let portValue = Int(portText), (1...65535).contains(portValue) else {
            throw ConfigurationError("SSH 端口必须是 1～65535 之间的整数。")
        }
        if !identityFile.isEmpty {
            guard identityFile.hasPrefix("/"), identityFile.utf8.count <= 4096,
                  !identityFile.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ConfigurationError("私钥必须是本机绝对路径，请通过“选择私钥”指定；不要填入私钥内容。")
            }
        }
        self.host = host
        self.port = portValue
        self.username = username
        self.identityFile = identityFile.isEmpty ? nil : identityFile
    }

    /// Argument array for exec, NEVER a shell command assembled with interpolation.
    /// Ignore local SSH configuration for this probe, including Match exec / ProxyCommand.
    public var arguments: [String] {
        var result = [
            "-F", "/dev/null", "-tt",
            "-o", "StrictHostKeyChecking=ask",
            "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-o", "PermitLocalCommand=no", "-o", "ClearAllForwardings=yes",
            "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-o", "EscapeChar=none", "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3",
            "-p", String(port), "-l", username
        ]
        if let identityFile {
            result += ["-o", "IdentitiesOnly=yes", "-i", identityFile]
        }
        return result + [host]
    }

    public var endpointLabel: String { "\(username) @ \(host) : \(port)" }
}
