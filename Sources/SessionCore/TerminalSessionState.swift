import Foundation

public enum TerminalSessionState: Equatable, Sendable {
    case idle, local, connecting, connected, switching, closing, closed, localFailed, disconnected

    public var isRemote: Bool { self == .connecting || self == .connected }
    public var acceptsInput: Bool { self == .local || isRemote }
    public var indicator: String {
        switch self {
        case .connected: "●"
        case .connecting, .switching: "◐"
        default: "○"
        }
    }
}

/// Only connection arguments, never passwords or a replayable remote command.
public struct ManualSSHInvocation: Codable, Equatable, Sendable {
    public let arguments: [String]
    public let directory: String
    public let endpoint: String
    public let environment: [String: String]
    // Optional for decoding messages from older helpers; never recover an endpoint from terminal text.
    public let resolvedHost: String?
    public let resolvedPort: Int?
    public let resolvedUsername: String?

    /// The shell has already performed quoting and expansion. Never parse keystrokes.
    public static func isInteractiveCandidate(_ arguments: [String]) -> Bool {
        var destination = false, index = 0
        let values = Set("bcDEeFIiJLlmopw"), flags = Set("46AaCKkqTtvXxYy")
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                return !destination && index + 2 == arguments.count
            }
            if argument.hasPrefix("-"), argument != "-" {
                let options = Array(argument.dropFirst())
                guard !options.isEmpty else { return false }
                for (offset, option) in options.enumerated() {
                    if values.contains(option) {
                        if offset == options.count - 1 {
                            index += 1
                            guard index < arguments.count else { return false }
                        }
                        break
                    }
                    guard flags.contains(option) else { return false }
                }
            } else {
                guard !destination, !argument.isEmpty else { return false }
                destination = true
            }
            index += 1
        }
        return destination
    }

    public init?(arguments: [String], directory: String, resolvedConfiguration: String, environment: [String: String] = [:]) {
        guard Self.isInteractiveCandidate(arguments), directory.hasPrefix("/"),
              arguments.reduce(0, { $0 + $1.utf8.count }) < 65536 else { return nil }
        var values: [String: String] = [:]
        for line in resolvedConfiguration.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
        }
        // Preserve native SSH semantics when user hooks, a remote command, a mux,
        // or background transport would conflict with an app-owned foreground PTY.
        for key in ["localcommand", "remotecommand", "controlpath"] {
            if let value = values[key], value != "none", !value.isEmpty { return nil }
        }
        guard [nil, "no", "false"].contains(values["forkafterauthentication"]),
              [nil, "no", "false"].contains(values["controlmaster"]),
              [nil, "no", "false", "0"].contains(values["controlpersist"]),
              [nil, "default", "shell"].contains(values["sessiontype"]),
              let host = values["hostname"], let user = values["user"], let port = values["port"],
              let configuration = try? SSHLaunchConfiguration(host: host, port: port, username: user) else { return nil }
        self.arguments = arguments; self.directory = directory; endpoint = configuration.endpointLabel
        resolvedHost = configuration.host; resolvedPort = configuration.port; resolvedUsername = configuration.username
        // This is a complete process environment, never an overlay on the GUI's
        // older environment. In particular an absent SSH_AUTH_SOCK stays absent.
        guard environment.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count + 2 }) <= 512 * 1024,
              environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") &&
                  !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0) }) else { return nil }
        self.environment = environment
    }
}
