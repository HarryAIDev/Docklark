import AppKit
import Foundation
import XCTest
import SessionCore
import CSafeFiles
import Darwin
@testable import Docklark

private final class LegacyVaultFixture: LegacyCredentialSource, @unchecked Sendable {
    private let lock = NSLock()
    var ssh: [String: String] = ["fixture-account": "fixture-ssh-password"]
    var ai: [String: Data] = ["fixture-ai": Data("fixture-api-secret".utf8), "history-key-v1": Data(repeating: 9, count: 32)]
    var denyAI = false
    private var counts = [0, 0, 0]
    var calls: [Int] { lock.lock(); defer { lock.unlock() }; return counts }
    func passwords() throws -> [String: String] { lock.lock(); defer { lock.unlock() }; counts[0] += 1; return ssh }
    func aiSecrets() throws -> [String: Data] { lock.lock(); defer { lock.unlock() }; counts[1] += 1; if denyAI { throw LocalVaultError.locked }; return ai }
    func cleanup() throws { lock.lock(); defer { lock.unlock() }; counts[2] += 1 }
}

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

    func testMigrationRetriesOnlyUnfinishedStagesAndNeverDeletesSource() async throws {
        let vault = vault(), source = LegacyVaultFixture(); try await vault.create(password: "fixture")
        source.denyAI = true
        do { try await LocalVaultMigration.copySecrets(vault: vault, source: source, historyExists: true); XCTFail() } catch LocalVaultError.locked {}
        let partial = try await vault.snapshot(requireComplete: false)
        XCTAssertTrue(partial.sshCopied); XCTAssertFalse(partial.aiCopied); XCTAssertFalse(partial.migrationComplete)
        source.denyAI = false
        try await LocalVaultMigration.copySecrets(vault: vault, source: source, historyExists: true)
        XCTAssertEqual(source.calls, [1, 2, 0])
        try await vault.update(requireComplete: false) { $0.migrationComplete = true }
        try await LocalVaultMigration.copySecrets(vault: vault, source: source, historyExists: true)
        XCTAssertEqual(source.calls, [1, 2, 0])
        let complete = try await vault.snapshot(); XCTAssertEqual(complete.ai["history-key-v1"], source.ai["history-key-v1"])
        vault.lock(); try await vault.unlock(password: "fixture")
        try await LocalVaultMigration.copySecrets(vault: vault, source: source, historyExists: true)
        XCTAssertEqual(source.calls, [1, 2, 0])
    }

    func testExistingHistoryWithoutItsKeyCannotCompleteMigration() async throws {
        let vault = vault(), source = LegacyVaultFixture(); source.ai = [:]
        try await vault.create(password: "fixture")
        do { try await LocalVaultMigration.copySecrets(vault: vault, source: source, historyExists: true); XCTFail() } catch LocalVaultError.verification {}
        let partial = try await vault.snapshot(requireComplete: false); XCTAssertFalse(partial.aiCopied)
        do { _ = try await vault.snapshot(); XCTFail() } catch LocalVaultError.notMigrated {}
    }

    func testStartupMigratesOnceAndSubsequentReleaseUnlocksWithoutSourceCalls() async throws {
        let vault = vault(), source = LegacyVaultFixture()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        XCTAssertTrue(store.upsert(ConnectionProfile(name: "old", host: "old.example.test", username: "fixture", authentication: .password)))
        let controller = LocalVaultController(vault: vault, source: source)
        var promptCount = 0
        controller.requestMasterPassword = { _ in promptCount += 1; return "fixture-master" }
        controller.configure(store: store)
        let requests = (0..<6).map { _ in Task { try await controller.ensureUnlocked() } }
        for request in requests { try await request.value }
        XCTAssertEqual(promptCount, 1); XCTAssertEqual(source.calls, [1, 1, 0])
        vault.lock()
        let nextRelease = LocalVaultController(vault: vault, source: source, permitsMigration: false)
        nextRelease.requestMasterPassword = { _ in "fixture-master" }; nextRelease.configure(store: store)
        try await nextRelease.ensureUnlocked()
        XCTAssertEqual(source.calls, [1, 1, 0])
        let state = try await vault.snapshot(); XCTAssertTrue(state.migrationComplete)
    }

    func testMissingPrivateFileKeepsMigrationIncompleteAndPreservesConfiguration() async throws {
        let vault = vault(), source = LegacyVaultFixture()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let original = ConnectionProfile(name: "missing", host: "missing.example.test", username: "fixture", identityFile: root.appendingPathComponent("absent-private-key").path, authentication: .privateKey)
        XCTAssertTrue(store.upsert(original))
        let controller = LocalVaultController(vault: vault, source: source)
        controller.requestMasterPassword = { _ in "fixture-master" }; controller.configure(store: store)
        do { try await controller.ensureUnlocked(); XCTFail() } catch {}
        let state = try await vault.snapshot(requireComplete: false)
        XCTAssertFalse(state.migrationComplete); XCTAssertEqual(store.value.connections, [original])
        XCTAssertEqual(source.calls, [1, 1, 0])
    }

    func testMigrationOfEncryptedExternalKeyBindsItsManagedIdentityWithoutDeletingSource() async throws {
        let fixtures = SSHKeyLibrary(directory: root.appendingPathComponent("FixtureKeys"))
        let originalKey = try fixtures.generate(name: "external", algorithm: .ed25519, comment: "fixture", passphrase: "fixture-passphrase")
        let path = fixtures.privateKeyURL(originalKey).path, vault = vault(), source = LegacyVaultFixture()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        XCTAssertTrue(store.upsert(ConnectionProfile(name: "old", host: "old.example.test", username: "fixture", identityFile: path, authentication: .privateKey)))
        let controller = LocalVaultController(vault: vault, source: source)
        controller.requestMasterPassword = { _ in "fixture-master" }; controller.requestPrivateKeyPassword = { _ in "fixture-passphrase" }
        controller.configure(store: store); try await controller.ensureUnlocked()
        let state = try await vault.snapshot(), key = try XCTUnwrap(state.keys.values.first)
        XCTAssertEqual(store.value.connections[0].managedKeyID, key.id)
        XCTAssertTrue(store.value.connections[0].identityFile.hasSuffix("key.pub")); XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(key.passphrase, "fixture-passphrase")
    }

    func testFutureReleaseRejectsUnmigratedDataAndCanRestoreBackupWithoutKeychain() async throws {
        let vault = vault(), source = LegacyVaultFixture()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        XCTAssertTrue(store.upsert(ConnectionProfile(name: "old", host: "old.example.test", username: "fixture")))
        let controller = LocalVaultController(vault: vault, source: source, permitsMigration: false)
        controller.requestMasterPassword = { _ in "fixture-master" }; controller.configure(store: store)
        do { try await controller.ensureUnlocked(); XCTFail() } catch LocalVaultError.notMigrated {}
        XCTAssertFalse(vault.exists); XCTAssertEqual(source.calls, [0, 0, 0]); XCTAssertEqual(store.value.connections.count, 1)
        try await controller.ensureUnlocked(forRestore: true)
        let state = try await vault.snapshot(); XCTAssertTrue(state.migrationComplete)
        XCTAssertEqual(source.calls, [0, 0, 0]); XCTAssertEqual(store.value.connections.count, 1)
    }

    func testCanceledMasterPasswordDoesNotCreateAFileOrReadKeychain() async throws {
        let vault = vault(), source = LegacyVaultFixture()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let controller = LocalVaultController(vault: vault, source: source)
        controller.requestMasterPassword = { _ in nil }; controller.configure(store: store)
        do { try await controller.ensureUnlocked(); XCTFail() } catch is CancellationError {}
        XCTAssertFalse(vault.exists); XCTAssertEqual(source.calls, [0, 0, 0])
    }

    func testProductionVaultCannotBeActivatedByAPreviewWithoutTheApplicationLease() async throws {
        XCTAssertFalse(ApplicationStartup.ownsDataDirectory)
        let source = LegacyVaultFixture(), local = vault()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: local))
        let controller = LocalVaultController(vault: .shared, source: source)
        controller.requestMasterPassword = { _ in XCTFail("A preview must not prompt for the production vault"); return nil }
        controller.configure(store: store)
        do { try await controller.ensureUnlocked(); XCTFail() } catch LocalVaultError.locked {}
        XCTAssertEqual(source.calls, [0, 0, 0])
    }

    func testLockDiscardsCredentialsAndReunlockDoesNotReadMigrationSource() async throws {
        let vault = vault(), source = LegacyVaultFixture()
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        let controller = LocalVaultController(vault: vault, source: source)
        controller.requestMasterPassword = { _ in "fixture-master" }; controller.configure(store: store)
        try await controller.ensureUnlocked(); controller.lock()
        for _ in 0..<100 where vault.isUnlocked { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(vault.isUnlocked)
        do { _ = try await vault.snapshot(); XCTFail() } catch LocalVaultError.locked {}
        try await controller.ensureUnlocked(); XCTAssertTrue(vault.isUnlocked)
        XCTAssertEqual(source.calls, [1, 1, 0])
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

    func testPrivateKeyAgentLoadsEncryptedBytesFromMemoryAndIsDestroyedOnClose() async throws {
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
        let agent = LocalSSHAgent(executable: executable); defer { agent.close() }
        let args = try await agent.prepare(key)
        let socket = try XCTUnwrap(args.first { $0.hasPrefix("IdentityAgent=") }).replacingOccurrences(of: "IdentityAgent=", with: "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: socket))
        let listing = try FileManager.default.contentsOfDirectory(atPath: URL(fileURLWithPath: socket).deletingLastPathComponent().path)
        XCTAssertEqual(Set(listing), ["agent", key.id.uuidString + ".pub"])
        let peer = xs_bridge_connect(socket)
        XCTAssertGreaterThanOrEqual(peer, 0)
        let agentPID = xs_bridge_peer_pid(peer); Darwin.close(peer)
        XCTAssertGreaterThan(agentPID, 1)
        agent.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socket))
        for _ in 0..<100 where xs_process_matches_executable(agentPID, "/usr/bin/ssh-agent") == 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(xs_process_matches_executable(agentPID, "/usr/bin/ssh-agent"), 0)
    }
}
