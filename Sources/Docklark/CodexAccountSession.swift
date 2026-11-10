import Foundation

/// ChatGPT authentication stays in one isolated app-server's memory. Requests
/// lease its callbacks so login checks and agent turns cannot route to each other.
@MainActor
final class CodexAccountSession {
    static let shared = CodexAccountSession()
    struct Lease {
        let id: UUID
        let client: CodexRPCClient
    }
    private let gate = PasswordOperationLock()
    private var client: CodexRPCClient?
    private var executable: URL?
    private var active: UUID?

    func acquire(settings: CodexPreferences) async throws -> Lease {
        if ApplicationStartup.ownsDataDirectory { try await LocalVaultController.shared.ensureUnlocked() }
        await gate.acquire()
        let id = UUID(); active = id
        var created: CodexRPCClient?
        do {
            try Task.checkCancellation()
            let path = CodexConfiguration.executable(settings.executable)
            if client?.running != true || executable != path {
                client?.close()
                let next = CodexRPCClient(); created = next; client = next; executable = path
                try await next.start(settings: settings)
            }
            guard active == id, let client, client.running else { throw CancellationError() }
            try Task.checkCancellation()
            return Lease(id: id, client: client)
        } catch {
            if active == id, let created, client === created { created.close(); client = nil; executable = nil }
            release(id: id); throw error
        }
    }
    func release(_ lease: Lease) { release(id: lease.id) }
    private func release(id: UUID) {
        guard active == id else { return }
        client?.onNotification = nil; client?.onRequest = nil; client?.onExit = nil
        active = nil; gate.release()
    }
    func close() {
        let current = client, leased = active != nil
        client = nil; executable = nil; active = nil
        current?.onExit?(CancellationError()); current?.close()
        if leased { gate.release() }
    }
}
