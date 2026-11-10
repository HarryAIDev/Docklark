import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
private final class VaultTestGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { continuation?.resume(); continuation = nil }
}

@MainActor
private final class SuspendedPasswords: PasswordVault {
    var values: [String: String] = [:]
    var readGate: VaultTestGate?
    var saveGate: VaultTestGate?
    var reads = 0
    var writes = 0
    func password(account: String) async throws -> String? {
        reads += 1
        if let readGate { self.readGate = nil; await readGate.wait() }
        return values[account]
    }
    func save(_ password: String, account: String) async throws {
        writes += 1
        if let saveGate { self.saveGate = nil; await saveGate.wait() }
        values[account] = password
    }
    func remove(account: String) async throws { values.removeValue(forKey: account) }
}

@MainActor
final class PasswordVaultIntegrationTests: XCTestCase {
    private func entered(_ gate: VaultTestGate) async throws {
        for _ in 0..<1000 {
            if gate.entered { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("The operation did not reach its suspension point")
    }
    private func profile(_ name: String) -> ConnectionProfile {
        ConnectionProfile(name: name, host: name + ".example.test", username: "tester", authentication: .password)
    }
    private func temporary() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkVaultTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func testConcurrentCatalogSavesSerializeAndPreserveBothConnections() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let passwords = SuspendedPasswords(), gate = VaultTestGate()
        passwords.saveGate = gate
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: passwords)
        var errors = 0; store.reportError = { _, _ in errors += 1 }
        let a = profile("a"), b = profile("b")
        let first = Task { await store.upsert(ConnectionEdit(profile: a, password: "alpha")) }
        try await entered(gate)
        let second = Task { await store.upsert(ConnectionEdit(profile: b, password: "beta")) }
        await Task.yield()
        XCTAssertEqual(passwords.writes, 1)
        XCTAssertFalse(store.modify { $0.commands.append(QuickCommand(name: "test", text: "pwd")) })
        gate.open()
        let results = await [first.value, second.value]
        XCTAssertEqual(results, [true, true])
        XCTAssertEqual(store.value.connections.map(\.id), [a.id, b.id])
        XCTAssertEqual(try store.file.load().connections.map(\.id), [a.id, b.id])
        XCTAssertEqual(passwords.values, [a.credentialAccount: "alpha", b.credentialAccount: "beta"])
        XCTAssertEqual(errors, 1)
    }

    func testAskpassCloseDuringUnlockDoesNotReturnPassword() async throws {
        let passwords = SuspendedPasswords(), gate = VaultTestGate(), profile = profile("a")
        passwords.readGate = gate; passwords.values[profile.credentialAccount] = "disposable"
        let context = try SSHAskPassContext(profile: profile, passwords: passwords)
        context.bind(sshPID: 12345)
        let request = SSHAskPassRequest(capability: context.capability, generation: context.generation,
                                       nonce: UUID(), prompt: "password:", kind: nil)
        let first = Task { try await context.authorize(request) }
        try await entered(gate)
        let replay = try await context.authorize(request)
        XCTAssertNil(replay)
        let next = SSHAskPassRequest(capability: context.capability, generation: context.generation,
                                    nonce: UUID(), prompt: "password:", kind: nil)
        let repeated = try await context.authorize(next)
        XCTAssertNil(repeated?.password)
        context.close(); gate.open()
        let result = try await first.value
        XCTAssertNil(result)
        XCTAssertEqual(passwords.reads, 1)
    }

    func testClosingSessionWhilePreparingCredentialsCannotStartSSH() async throws {
        _ = NSApplication.shared
        let gate = VaultTestGate(), passwords = SuspendedPasswords()
        let session = try SSHSession(profile: profile("a"), passwords: passwords, preparePasswordAccess: { _ in
            await gate.wait(); return true
        })
        session.start()
        try await entered(gate)
        XCTAssertFalse(session.isRunning)
        session.close(); gate.open()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(session.state, .closed)
        XCTAssertFalse(session.isRunning)
        XCTAssertEqual(passwords.reads, 0)
    }

}
