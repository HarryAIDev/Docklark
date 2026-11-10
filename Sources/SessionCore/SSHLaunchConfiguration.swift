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
    public let authentication: SSHAuthenticationMethod
    public let options: ConnectionOptions
    public let executable = "/usr/bin/ssh"

    public init(host: String, port: String, username: String, identityFile: String = "",
                authentication: SSHAuthenticationMethod? = nil, options: ConnectionOptions = ConnectionOptions()) throws {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostChars = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:%")
        guard !host.isEmpty, host.utf8.count <= 253, !host.hasPrefix("-"),
              (!host.contains(":") || host.filter({ $0 == ":" }).count >= 2),
              host.unicodeScalars.allSatisfy({ hostChars.contains($0) }) else {
            throw ConfigurationError(L10n.text("ssh_launch_configuration.enter_an_ip_address_or_ascii_hostname_without_ssh"))
        }
        guard !username.isEmpty, username.utf8.count <= 256, !username.hasPrefix("-"),
              username.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0) &&
                  !CharacterSet.whitespacesAndNewlines.contains($0)
              }) else {
            throw ConfigurationError(L10n.text("ssh_launch_configuration.enter_a_valid_ssh_username_without_spaces_or_control"))
        }
        guard !portText.isEmpty, portText.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let portValue = Int(portText), (1...65535).contains(portValue) else {
            throw ConfigurationError(L10n.text("ssh_launch_configuration.the_ssh_port_must_be_an_integer_between_1"))
        }
        if !identityFile.isEmpty {
            guard identityFile.hasPrefix("/"), identityFile.utf8.count <= 4096,
                  !identityFile.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ConfigurationError(L10n.text("ssh_launch_configuration.the_private_key_must_be_an_absolute_local_path"))
            }
        }
        let method = authentication ?? (identityFile.isEmpty ? .interactive : .privateKey)
        if method == .privateKey && identityFile.isEmpty {
            throw ConfigurationError(L10n.text("ssh_launch_configuration.select_a_local_private_key_file_for_private_key"))
        }
        if method == .password && !identityFile.isEmpty {
            throw ConfigurationError(L10n.text("ssh_launch_configuration.password_authentication_cannot_also_specify_a_private_key"))
        }
        try options.validate()
        self.options = options
        self.host = host
        self.port = portValue
        self.username = username
        self.identityFile = identityFile.isEmpty ? nil : identityFile
        self.authentication = method
    }

    /// Argument array for exec, NEVER a shell command assembled with interpolation.
    /// Ignore local SSH configuration, including Match exec / ProxyCommand.
    public var arguments: [String] {
        var result = [
            "-F", "/dev/null", "-tt",
            "-o", "IgnoreUnknown=UseKeychain", "-o", "UseKeychain=no", "-o", "AddKeysToAgent=no",
            "-o", "StrictHostKeyChecking=ask",
            "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-o", "PermitLocalCommand=no",
            "-o", "ClearAllForwardings=\((options.forwards ?? []).filter(\.startsAutomatically).isEmpty ? "yes" : "no")",
            "-o", "ExitOnForwardFailure=yes", "-o", "GatewayPorts=no",
            "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-o", "EscapeChar=none", "-o", "ConnectTimeout=\(options.connectTimeout ?? 15)",
            "-o", "ServerAliveInterval=\(options.keepAliveInterval ?? 30)",
            "-o", "ServerAliveCountMax=\(options.keepAliveCount ?? 3)",
            "-o", "Compression=\(options.compression == true ? "yes" : "no")",
            "-p", String(port), "-l", username
        ]
        if authentication == .password {
            result += ["-o", "PreferredAuthentications=password,keyboard-interactive",
                       "-o", "PubkeyAuthentication=no", "-o", "GSSAPIAuthentication=no",
                       "-o", "PasswordAuthentication=yes", "-o", "KbdInteractiveAuthentication=yes"]
        }
        if let identityFile {
            result += ["-o", "IdentitiesOnly=yes", "-i", identityFile]
        }
        for forward in (options.forwards ?? []).filter(\.startsAutomatically) { result += [forward.kind.flag, forward.specification] }
        return result + [host]
    }

    public var endpointLabel: String { "\(username) @ \(host) : \(port)" }
}
