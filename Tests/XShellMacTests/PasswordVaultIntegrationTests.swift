import AppKit
import SessionCore
import XCTest
@testable import XShellMac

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

    func testControllerMigratesOnlyReferencedAccountsAndResumesCleanup() async throws {
        _ = NSApplication.shared
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let backend = MemoryPasswordKeychain(), a = profile("a")
        backend.configure { $0.legacy = [a.credentialAccount: "alpha", "orphan": "keep"]; $0.failCleanup = true }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"),
                                 passwords: KeychainPasswords(backend: backend))
        XCTAssertTrue(store.upsert(a))
        let controller = PasswordMigrationController(store: store)
        controller.confirmMigration = { true }
        let failed = await controller.run()
        XCTAssertFalse(failed)
        XCTAssertEqual(controller.progress.pendingCleanup, 1)
        backend.configure { $0.failCleanup = false }
        let resumed = await controller.run()
        XCTAssertTrue(resumed)
        XCTAssertEqual(backend.snapshot().legacy, ["orphan": "keep"])
        let ready = await controller.prepareAccess(account: a.credentialAccount)
        XCTAssertTrue(ready)
    }

    func testDecliningMigrationDoesNotReadLegacySecrets() async throws {
        _ = NSApplication.shared
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let backend = MemoryPasswordKeychain(), a = profile("a")
        backend.configure { $0.legacy = [a.credentialAccount: "alpha"] }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"),
                                 passwords: KeychainPasswords(backend: backend))
        XCTAssertTrue(store.upsert(a))
        let controller = PasswordMigrationController(store: store)
        var confirmations = 0
        controller.confirmMigration = { confirmations += 1; return false }
        let ready = await controller.prepareAccess(account: a.credentialAccount)
        XCTAssertFalse(ready)
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(backend.snapshot().legacyReads.isEmpty)
        XCTAssertTrue(backend.snapshot().deleted.isEmpty)
    }

    func testConcurrentConnectionsShareOneMigrationAndOneDecline() async throws {
        _ = NSApplication.shared
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let backend = MemoryPasswordKeychain(), a = profile("a"), b = profile("b")
        backend.configure { $0.legacy = [a.credentialAccount: "alpha", b.credentialAccount: "beta"] }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"),
                                 passwords: KeychainPasswords(backend: backend))
        XCTAssertTrue(store.upsert(a)); XCTAssertTrue(store.upsert(b))
        let controller = PasswordMigrationController(store: store), choice = VaultTestGate()
        var confirmations = 0
        controller.confirmMigration = { confirmations += 1; await choice.wait(); return false }
        let initial = Task { await controller.run() }
        try await entered(choice)
        let first = Task { await controller.prepareAccess(account: a.credentialAccount) }
        let second = Task { await controller.prepareAccess(account: b.credentialAccount) }
        await Task.yield(); choice.open()
        let declined = await [initial.value, first.value, second.value]
        XCTAssertEqual(declined, [false, false, false])
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(backend.snapshot().legacyReads.isEmpty)
        controller.confirmMigration = { confirmations += 1; return true }
        let retryA = Task { await controller.prepareAccess(account: a.credentialAccount) }
        let retryB = Task { await controller.prepareAccess(account: b.credentialAccount) }
        let ready = await [retryA.value, retryB.value]
        XCTAssertEqual(ready, [true, true])
        XCTAssertEqual(confirmations, 2)
        XCTAssertEqual(Set(backend.snapshot().legacyReads), [a.credentialAccount, b.credentialAccount])
        XCTAssertEqual(backend.snapshot().legacyReads.count, 2)
    }

    func testMigrationProgressWindowFitsLabelsAndControls() async throws {
        _ = NSApplication.shared
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: SuspendedPasswords())
        let controller = PasswordMigrationController(store: store)
        controller.showProgress()
        defer { controller.progressWindow?.close() }
        controller.update(.init(processed: 2, total: 4))
        let window = try XCTUnwrap(controller.progressWindow), root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        let stack = try XCTUnwrap(root.subviews.first as? NSStackView)
        for view in stack.arrangedSubviews {
            let rect = view.convert(view.bounds, to: root)
            XCTAssertTrue(root.bounds.insetBy(dx: -1, dy: -1).contains(rect), "\(type(of: view)): \(rect)")
            XCTAssertGreaterThan(rect.height, 0)
        }
        if let output = ProcessInfo.processInfo.environment["DOCKLARK_VAULT_PREVIEW_DIR"] {
            let directory = URL(fileURLWithPath: output, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Native controls are compositor-backed; cacheDisplay omits their button text/background.
            // Capture only this disposable fixture window, following the existing workspace UI tests.
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                root.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(120))
                let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l", String(window.windowNumber),
                    directory.appendingPathComponent("password-migration-\(L10n.language.rawValue)-\(name).png").path]
                try capture.run(); capture.waitUntilExit()
                XCTAssertEqual(capture.terminationStatus, 0)
            }
        }
    }
}
