import AppKit
import Foundation
import XCTest
import SessionCore
import CSafeFiles
import Darwin
@testable import Docklark

@MainActor
final class LocalCredentialVaultTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-local-vault-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private func vault(_ name: String = "vault.bin") -> LocalCredentialVault { LocalCredentialVault(url: root.appendingPathComponent(name)) }

    func testRestartUnlocksAllCredentialKindsWithoutAnyKeychainBackend() async throws {
        let vault = vault(); try await vault.create(password: "  主密码🙂\0  ", completed: true)
        let passwords = LocalPasswords(vault: vault), ai = LocalAISecrets(vault: vault)
        try await passwords.save("fixture-server-password", account: "server")
        try await ai.write(Data("fixture-api-key".utf8), account: "provider")
        let history = try await ai.historyKeyForPersistence()
        let bytes = try Data(contentsOf: vault.url)
        for plaintext in ["fixture-server-password", "fixture-api-key", "主密码", "server", "provider"] { XCTAssertNil(bytes.range(of: Data(plaintext.utf8))) }
        let permissions = try FileManager.default.attributesOfItem(atPath: vault.url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        vault.lock(); XCTAssertFalse(vault.isUnlocked)
        do { _ = try await passwords.password(account: "server"); XCTFail("Locked access must fail") } catch LocalVaultError.locked {}
        let restarted = LocalCredentialVault(url: vault.url)
        try await restarted.unlock(password: "  主密码🙂\0  ")
        let state = try await restarted.snapshot()
        XCTAssertEqual(state.passwords["server"], "fixture-server-password")
        XCTAssertEqual(state.ai["provider"], Data("fixture-api-key".utf8)); XCTAssertEqual(state.ai["history-key-v1"], history)
    }

    func testIncorrectPasswordAndCiphertextTamperingPreserveOriginalFile() async throws {
        let vault = vault(); try await vault.create(password: "fixture-master", completed: true)
        let original = try Data(contentsOf: vault.url); vault.lock()
        do { try await vault.unlock(password: "incorrect"); XCTFail() } catch LocalVaultError.wrongPassword {}
        XCTAssertEqual(try Data(contentsOf: vault.url), original); XCTAssertFalse(vault.isUnlocked)
        for offset in [LocalVaultCipher.magic.count + 1, original.count - 1] {
            var changed = original; changed[offset] ^= 1; try changed.write(to: vault.url)
            do { try await vault.unlock(password: "fixture-master"); XCTFail() } catch LocalVaultError.wrongPassword {}
            XCTAssertEqual(try Data(contentsOf: vault.url), changed)
        }
    }

    func testUnknownFormatAndExistingFilesAreNeverOverwrittenByCreate() async throws {
        let vault = vault(); let original = Data("future-vault-format".utf8); try original.write(to: vault.url)
        do { try await vault.create(password: "fixture-master"); XCTFail() } catch LocalVaultError.conflict {}
        do { try await vault.unlock(password: "fixture-master"); XCTFail() } catch LocalVaultError.invalidFile {}
        XCTAssertEqual(try Data(contentsOf: vault.url), original)
    }

    func testExternalReplacementInvalidatesCachedCredentialsInsteadOfOverwriting() async throws {
        let vault = vault(); try await vault.create(password: "fixture-master", completed: true)
        let replacement = Data("external-data".utf8); try replacement.write(to: vault.url)
        do { try await vault.update { $0.passwords["test"] = "fixture" }; XCTFail() } catch LocalVaultError.conflict {}
        XCTAssertFalse(vault.isUnlocked); XCTAssertEqual(try Data(contentsOf: vault.url), replacement)
    }

    func testChangingMasterPasswordRetainsDataAndOnlyRewrapsTheDataKey() async throws {
        let vault = vault(); try await vault.create(password: "old-password", completed: true)
        try await vault.update { $0.passwords["test"] = "fixture-password" }
        let before = try LocalVaultCipher.parse(Data(contentsOf: vault.url))
        try await vault.changePassword("new-password")
        let after = try LocalVaultCipher.parse(Data(contentsOf: vault.url))
        XCTAssertEqual(before.payload, after.payload); XCTAssertNotEqual(before.wrappedKey, after.wrappedKey)
        vault.lock()
        do { try await vault.unlock(password: "old-password"); XCTFail() } catch LocalVaultError.wrongPassword {}
        try await vault.unlock(password: "new-password")
        let payload = try await vault.snapshot(); XCTAssertEqual(payload.passwords["test"], "fixture-password")
    }

    func testConcurrentWritesAndHistoryCreationDoNotLoseCredentials() async throws {
        let vault = vault(); try await vault.create(password: "fixture", completed: true)
        let ai = LocalAISecrets(vault: vault)
        let tasks = (0..<15).map { n in Task { try await ai.write(Data("value-\(n)".utf8), account: "provider-\(n)") } }
        let histories = (0..<8).map { _ in Task { try await ai.historyKeyForPersistence() } }
        for task in tasks { try await task.value }
        var keys = Set<Data>(); for task in histories { keys.insert(try await task.value) }
        XCTAssertEqual(keys.count, 1)
        let payload = try await vault.snapshot(); XCTAssertEqual(payload.ai.count, 16)
    }

    func testMigratedVaultReopensWithPasswordsAIAndHistoryKeyWithoutReinitialization() async throws {
        let vault = vault(); try await vault.create(password: "fixture-master", completed: true)
        let history = Data(repeating: 9, count: 32)
        try await vault.update {
            $0.passwords["fixture-account"] = "fixture-password"
            $0.ai["fixture-ai"] = Data("fixture-api-key".utf8)
            $0.ai[AISecretPolicy.historyAccount] = history
        }
        let before = try Data(contentsOf: vault.url); vault.lock()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let controller = LocalVaultController(vault: vault)
        var prompts = 0
        controller.requestMasterPassword = { create in XCTAssertFalse(create); prompts += 1; return "fixture-master" }
        controller.configure(store: store)
        let startup = try XCTUnwrap(controller.beginStartupUnlock())
        XCTAssertNil(controller.beginStartupUnlock())
        let requests = (0..<6).map { _ in Task { try await controller.ensureUnlocked() } }
        try await startup.value
        for request in requests { try await request.value }
        let state = try await vault.snapshot()
        XCTAssertEqual(prompts, 1); XCTAssertEqual(state.passwords["fixture-account"], "fixture-password")
        XCTAssertEqual(state.ai["fixture-ai"], Data("fixture-api-key".utf8)); XCTAssertEqual(state.ai[AISecretPolicy.historyAccount], history)
        XCTAssertEqual(try Data(contentsOf: vault.url), before)
    }

    func testLegacyBackupSetupAtStartupPreservesOldConfigurationUntilRestore() async throws {
        let vault = vault()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        XCTAssertTrue(store.upsert(ConnectionProfile(name: "old", host: "old.example.test", username: "fixture")))
        let before = try Data(contentsOf: store.file.url)
        let cancelled = LocalVaultController(vault: vault)
        cancelled.requestMasterPassword = { _ in nil }; cancelled.configure(store: store)
        do { try await XCTUnwrap(cancelled.beginStartupUnlock()).value; XCTFail() } catch is CancellationError {}
        XCTAssertFalse(vault.exists)

        let controller = LocalVaultController(vault: vault)
        var prompts = 0
        controller.requestMasterPassword = { create in XCTAssertTrue(create); prompts += 1; return "fixture-master" }
        controller.configure(store: store)
        try await XCTUnwrap(controller.beginStartupUnlock()).value
        do { try await controller.ensureUnlocked(); XCTFail() } catch LocalVaultError.notMigrated {}
        let prepared = try await vault.snapshot(requireComplete: false)
        XCTAssertFalse(prepared.migrationComplete)
        try await controller.ensureUnlocked(forRestore: true)
        let state = try await vault.snapshot(); XCTAssertTrue(state.migrationComplete)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(try Data(contentsOf: store.file.url), before)
    }

    func testIncompleteMigrationFileIsNotOverwrittenOrMarkedCompleteOnUnlock() async throws {
        let vault = vault(); try await vault.create(password: "fixture-master", completed: false)
        try await vault.update(requireComplete: false) { $0.passwords["copied"] = "fixture-password"; $0.sshCopied = true }
        let before = try Data(contentsOf: vault.url)
        vault.lock()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let controller = LocalVaultController(vault: vault); controller.configure(store: store)
        controller.requestMasterPassword = { create in XCTAssertFalse(create); return "fixture-master" }
        do { try await XCTUnwrap(controller.beginStartupUnlock()).value; XCTFail() } catch LocalVaultError.notMigrated {}
        do { try await controller.ensureUnlocked(); XCTFail() } catch LocalVaultError.notMigrated {}
        let state = try await vault.snapshot(requireComplete: false)
        XCTAssertFalse(state.migrationComplete); XCTAssertEqual(state.passwords["copied"], "fixture-password")
        XCTAssertEqual(try Data(contentsOf: vault.url), before)
    }

    func testFreshVaultCanOnlyBeCreatedAtStartup() async throws {
        let vault = vault()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let controller = LocalVaultController(vault: vault); controller.configure(store: store)
        var prompts = 0
        controller.requestMasterPassword = { create in XCTAssertTrue(create); prompts += 1; return "fixture-master" }
        do { try await controller.ensureUnlocked(); XCTFail() } catch LocalVaultError.locked {}
        XCTAssertEqual(prompts, 0)
        XCTAssertFalse(vault.exists)
        try await XCTUnwrap(controller.beginStartupUnlock()).value
        let state = try await vault.snapshot(); XCTAssertTrue(state.migrationComplete)
        XCTAssertEqual(prompts, 1)
    }

    func testCancellingStartupKeepsVaultUnavailableWithoutAnotherPrompt() async throws {
        let vault = vault()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let controller = LocalVaultController(vault: vault); controller.configure(store: store)
        var prompts = 0
        controller.requestMasterPassword = { _ in prompts += 1; return nil }
        do { try await XCTUnwrap(controller.beginStartupUnlock()).value; XCTFail() } catch is CancellationError {}
        do { try await controller.ensureUnlocked(); XCTFail() } catch LocalVaultError.locked {}
        do { try await controller.ensureUnlocked(forRestore: true); XCTFail() } catch LocalVaultError.locked {}
        XCTAssertNil(controller.beginStartupUnlock())
        XCTAssertEqual(prompts, 1)
        XCTAssertFalse(vault.exists)
    }

    func testProductionVaultCannotBeActivatedByAPreviewWithoutTheApplicationLease() async throws {
        XCTAssertFalse(ApplicationStartup.ownsDataDirectory)
        let local = vault()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: local))
        let controller = LocalVaultController(vault: .shared)
        controller.requestMasterPassword = { _ in XCTFail("A preview must not prompt for the production vault"); return nil }
        controller.configure(store: store)
        XCTAssertNil(controller.beginStartupUnlock())
        do { try await controller.ensureUnlocked(); XCTFail() } catch LocalVaultError.locked {}
    }

    func testManualLockDiscardsCredentialsUntilNextStartup() async throws {
        let vault = vault()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let controller = LocalVaultController(vault: vault)
        var prompts = 0
        controller.requestMasterPassword = { _ in prompts += 1; return "fixture-master" }
        controller.configure(store: store)
        try await XCTUnwrap(controller.beginStartupUnlock()).value
        controller.lock()
        for _ in 0..<100 where vault.isUnlocked { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(vault.isUnlocked)
        do { _ = try await vault.snapshot(); XCTFail() } catch LocalVaultError.locked {}
        do { try await controller.ensureUnlocked(); XCTFail() } catch LocalVaultError.locked {}
        XCTAssertNil(controller.beginStartupUnlock())
        XCTAssertEqual(prompts, 1)

        let restarted = LocalVaultController(vault: vault)
        restarted.configure(store: store)
        restarted.requestMasterPassword = { create in XCTAssertFalse(create); prompts += 1; return "fixture-master" }
        try await XCTUnwrap(restarted.beginStartupUnlock()).value
        XCTAssertTrue(vault.isUnlocked)
        XCTAssertEqual(prompts, 2)
    }

    func testEncryptedKeyLibraryStoresNoPrivateMaterialInItsPublicDirectory() async throws {
        let vault = vault(); try await vault.create(password: "fixture", completed: true)
        let library = SSHKeyLibrary(directory: root.appendingPathComponent("Keys"), secrets: LocalSSHKeyStorage(vault: vault))
        let record = try library.generate(name: "test", algorithm: .ed25519, comment: "fixture", passphrase: "")
        let material = try await vault.snapshot().keys[record.id.uuidString]
        XCTAssertFalse(material?.passphrase.isEmpty ?? true)
        XCTAssertEqual(try library.privateKeyData(record), material?.data)
        let files = try FileManager.default.contentsOfDirectory(atPath: library.privateKeyURL(record).deletingLastPathComponent().path)
        XCTAssertEqual(Set(files), ["key.pub", "metadata.json"])
        vault.lock()
        XCTAssertThrowsError(try library.privateKeyData(record))
    }

    func testPrivateKeyImportPreservesSourceAndDoesNotCreatePlaintextCopy() async throws {
        let original = SSHKeyLibrary(directory: root.appendingPathComponent("Original"))
        let record = try original.generate(name: "source", algorithm: .ed25519, comment: "fixture", passphrase: "")
        let bytes = try original.privateKeyData(record)
        let vault = vault(); try await vault.create(password: "fixture", completed: true)
        let target = SSHKeyLibrary(directory: root.appendingPathComponent("Encrypted"), secrets: LocalSSHKeyStorage(vault: vault))
        let imported = try target.importKey(from: original.privateKeyURL(record), name: "imported", privateKey: true)
        XCTAssertEqual(try target.privateKeyData(imported), bytes)
        XCTAssertEqual(try original.privateKeyData(record), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.directory.appendingPathComponent(imported.id.uuidString).appendingPathComponent("key").path))
    }

    func testScreenLockAndSleepClearPrivateKeyAgentWhileVaultStaysUnlocked() async throws {
        let pipe = try LocalSSHAgent.privatePipe()
        XCTAssertNotEqual(fcntl(pipe.fileHandleForReading.fileDescriptor, F_GETFD) & FD_CLOEXEC, 0)
        XCTAssertNotEqual(fcntl(pipe.fileHandleForWriting.fileDescriptor, F_GETFD) & FD_CLOEXEC, 0)
        try pipe.fileHandleForReading.close(); try pipe.fileHandleForWriting.close()
        let source = SSHKeyLibrary(directory: root.appendingPathComponent("FixtureKeys"))
        let record = try source.generate(name: "source", algorithm: .ed25519, comment: "fixture", passphrase: "fixture-key-passphrase")
        let key = try LocalSSHKeyStorage.readSource(path: source.privateKeyURL(record).path, id: record.id, name: "source", passphrase: "fixture-key-passphrase")
        try FileManager.default.removeItem(at: source.directory)
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Docklark").path
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable))
        let vault = vault()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let controller = LocalVaultController(vault: vault); controller.configure(store: store)
        var prompts = 0
        controller.requestMasterPassword = { _ in prompts += 1; return "fixture-master" }
        try await XCTUnwrap(controller.beginStartupUnlock()).value
        try await vault.update { $0.keys[key.id.uuidString] = key }

        let agent = LocalSSHAgent(executable: executable); defer { agent.close() }
        let workspace = NotificationCenter(), screen = NotificationCenter()
        agent.observeSystemTransitions(workspace: workspace, screen: screen)
        for (center, name) in [(screen, Notification.Name("com.apple.screenIsLocked")), (workspace, NSWorkspace.willSleepNotification)] {
            let stored = try await vault.snapshot().keys[key.id.uuidString]
            let args = try await agent.prepare(XCTUnwrap(stored))
            let socket = try XCTUnwrap(args.first { $0.hasPrefix("IdentityAgent=") }).replacingOccurrences(of: "IdentityAgent=", with: "")
            XCTAssertTrue(FileManager.default.fileExists(atPath: socket))
            let listing = try FileManager.default.contentsOfDirectory(atPath: URL(fileURLWithPath: socket).deletingLastPathComponent().path)
            XCTAssertEqual(Set(listing), ["agent", key.id.uuidString + ".pub"])
            let peer = xs_bridge_connect(socket)
            XCTAssertGreaterThanOrEqual(peer, 0)
            let agentPID = xs_bridge_peer_pid(peer); Darwin.close(peer)
            XCTAssertGreaterThan(agentPID, 1)
            center.post(name: name, object: nil)
            XCTAssertFalse(FileManager.default.fileExists(atPath: socket))
            for _ in 0..<100 where xs_process_matches_executable(agentPID, "/usr/bin/ssh-agent") == 1 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(xs_process_matches_executable(agentPID, "/usr/bin/ssh-agent"), 0)
            try await controller.ensureUnlocked()
            XCTAssertTrue(vault.isUnlocked)
        }
        XCTAssertEqual(prompts, 1)
    }
}
