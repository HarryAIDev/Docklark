import Foundation
import SessionCore

/// The displayed identity survives local shells and failed connection attempts.
/// Only an authenticated SSH connection commits a different target's name.
struct SessionTabTitle {
    struct Target: Equatable {
        let host: String
        let port: Int
        let username: String

        init(configuration: SSHLaunchConfiguration) {
            host = configuration.host.lowercased(); port = configuration.port; username = configuration.username
        }
        init?(invocation: ManualSSHInvocation) {
            guard let host = invocation.resolvedHost, let port = invocation.resolvedPort,
                  let username = invocation.resolvedUsername else { return nil }
            self.host = host.lowercased(); self.port = port; self.username = username
        }
    }

    private var target: Target?
    private var automaticName: String
    var customName: String?
    private(set) var terminalTitle = ""
    var displayName: String { customName ?? automaticName }

    init(name: String, target: Target) {
        automaticName = name; self.target = target
    }
    func title(showTerminalTitle: Bool) -> String {
        customName ?? (showTerminalTitle && !terminalTitle.isEmpty ? terminalTitle : automaticName)
    }
    mutating func connected(name: String, target: Target?) {
        if target == nil || target != self.target {
            customName = nil; terminalTitle = ""
        }
        automaticName = name; self.target = target
    }
    @discardableResult
    mutating func updateTerminalTitle(_ title: String) -> Bool {
        let visible = String(String.UnicodeScalarView(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = visible.isEmpty ? "" : WorkspaceMenuRules.displayTitle(visible)
        guard clean != terminalTitle else { return false }
        terminalTitle = clean; return true
    }
}
