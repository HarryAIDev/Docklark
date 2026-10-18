import Foundation

/// OSC metadata is untrusted display data, never proof of the SFTP host identity.
public struct ShellIntegrationState: Sendable, Equatable {
    public private(set) var directory: URL?
    public private(set) var commandRunning = false
    public private(set) var exitStatus: Int?
    public private(set) var completedCommands = 0
    public init() {}
    /// Returns true only for a command completion paired with a prior start.
    @discardableResult
    public mutating func consume(code: Int, payload: String) -> Bool {
        guard payload.utf8.count <= 8192, !payload.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        if code == 7 {
            guard let url = URL(string: payload), url.scheme == "file", url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil, url.path.hasPrefix("/"),
                  !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
            directory = url; return false
        }
        guard code == 133 else { return false }
        let parts = payload.split(separator: ";", omittingEmptySubsequences: false)
        switch parts.first {
        case "A": commandRunning = false
        case "C": commandRunning = true; exitStatus = nil
        case "D":
            let finished = commandRunning; commandRunning = false
            exitStatus = parts.count > 1 ? Int(parts[1]) : nil
            if finished { completedCommands += 1 }
            return finished
        default: break
        }
        return false
    }
}

public enum TerminalLinkPolicy {
    public static func url(_ value: String) -> URL? {
        guard value.utf8.count <= 8192, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
