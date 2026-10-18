import AppKit
import Network
import SessionCore

/// A long-lived attempt made by the app itself lets macOS present its standard
/// LAN permission prompt. A short-lived ssh child can exit before that prompt
/// appears (Apple TN3179 / FB16131937). This never changes system permissions.
@MainActor
final class LocalNetworkAccess {
    static let shared = LocalNetworkAccess()
    private var attempts: [UUID: NWConnection] = [:]
    func request(host: String, port: Int, completion: @escaping @MainActor () -> Void) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(exactly: port) ?? 0), port.rawValue != 0 else { return }
        let id = UUID(), connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        attempts[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard case .ready = state else { return }
            Task { @MainActor in
                guard let self, self.attempts.removeValue(forKey: id) != nil else { return }
                connection.cancel(); completion()
            }
        }
        connection.start(queue: .global(qos: .utility))
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, let pending = self.attempts.removeValue(forKey: id) else { return }
            pending.cancel()
            message(L10n.text("terminal_improvements.network_access"), L10n.text("terminal_improvements.network_access_failed"))
        }
    }
}
