import Foundation

/// Only the authentication choice is serialised. Secrets never belong in a profile.
public enum SSHAuthenticationMethod: String, Codable, CaseIterable, Sendable {
    case password, privateKey, interactive

    public var title: String {
        switch self {
        case .password: "密码"
        case .privateKey: "私钥"
        case .interactive: "终端交互（兼容旧配置）"
        }
    }
}

public enum SSHPasswordPolicy {
    // OpenSSH's askpass reader has a 1024-byte buffer, including newline and NUL.
    public static func validate(_ password: String) throws {
        guard !password.isEmpty, password.utf8.count <= 1022,
              !password.contains("\0"), !password.contains("\r"), !password.contains("\n") else {
            throw ConfigurationError("密码须为 1～1022 字节，不能包含换行或 NUL；首尾空格会原样保留。")
        }
    }

    /// Do not give a stored password to OTP, passphrase, host-key or arbitrary prompts.
    /// This recognises authentication prompts from askpass, never terminal output.
    public static func isPasswordPrompt(_ prompt: String, username: String, host: String) -> Bool {
        let value = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return value == "\(username)@\(host)'s password:"
            || ["password:", "密码:", "密码："].contains(value.lowercased())
    }

    public static func isHostConfirmation(_ prompt: String) -> Bool {
        let value = prompt.lowercased()
        return value.contains("are you sure you want to continue connecting") && value.contains("yes/no")
    }
}

public enum SSHCredentialKey {
    /// Endpoint-bound: editing a host, port or username must not reuse another host's password.
    public static func account(id: UUID, host: String, port: Int, username: String) -> String {
        let parts = [id.uuidString, host, String(port), username]
        // Length prefixes avoid delimiter collisions in otherwise valid usernames/hosts.
        return parts.map { "\($0.utf8.count):\($0)" }.joined()
    }
}
