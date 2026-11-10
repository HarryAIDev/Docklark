import AppKit
import Foundation
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class FullCredentialBackupTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-full-backup-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private func environment(_ name: String) async throws -> (CatalogStore, LocalCredentialVault) {
        let directory = root.appendingPathComponent(name)
        let vault = LocalCredentialVault(url: directory.appendingPathComponent("Secrets/vault.bin"))
        try await vault.create(password: "fixture-master", completed: true)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: LocalPasswords(vault: vault))
        store.reportError = { title, detail in XCTFail(title + ": " + detail) }
        return (store, vault)
    }
    private func seed(_ store: CatalogStore, _ vault: LocalCredentialVault) async throws -> (ConnectionProfile, ConnectionProfile, AIProviderConfiguration) {
        let library = SSHKeyLibrary(directory: root.appendingPathComponent("Fixture"), secrets: LocalSSHKeyStorage(vault: vault))
        let key = try library.generate(name: "test", algorithm: .ed25519, comment: "fixture", passphrase: "fixture-key-pass")
        let password = ConnectionProfile(name: "password", host: "password.example.test", username: "fixture", authentication: .password)
        var identity = ConnectionProfile(id: UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!, name: "identity", host: "identity.example.test", username: "fixture", identityFile: library.privateKeyURL(key).path, authentication: .privateKey)
        identity.managedKeyID = key.id
        XCTAssertTrue(store.modify { $0.connections = [password, identity] })
        var provider = AIProviderConfiguration(name: "fixture-provider"); provider.model = "fixture-model"
        var configuration = AIConfigurationFile(); configuration.providers = [provider]; configuration.defaultProviderID = provider.id
        let aiURL = store.file.url.deletingLastPathComponent().appendingPathComponent("AI/providers.json")
        try VaultFileIO.write(JSONEncoder().encode(configuration), to: aiURL)
        let credential = try JSONEncoder().encode(AICredentials(apiKey: "fixture-ai-api-key", headers: ["X-API-Secret": "fixture-custom-header"]))
        let p = provider
        try await vault.update {
            $0.passwords[password.credentialAccount] = "fixture-connection-password"
            $0.ai[p.secretReference.uuidString] = credential
            $0.ai["google-oauth-client-" + p.id.uuidString] = Data("fixture-oauth-client".utf8)
            $0.ai["google-oauth-session-" + p.id.uuidString] = Data("fixture-oauth-session".utf8)
            $0.ai[AISecretPolicy.historyAccount] = Data(repeating: 5, count: 32)
        }
        return (password, identity, provider)
    }

    func testV2RoundTripRestoresPasswordsPrivateKeysAndAIWithNewIDs() async throws {
        let (source, vault) = try await environment("source")
        let (password, identity, provider) = try await seed(source, vault)
        let snapshot = try await VaultBackupTransaction.snapshot(store: source, ids: nil, vault: vault)
        XCTAssertEqual(snapshot.contents.privateKeys?.count, 1)
        XCTAssertNil(snapshot.contents.aiSecrets?[AISecretPolicy.historyAccount])
        XCTAssertTrue(snapshot.contents.privateKeys?.allSatisfy { $0.sourcePaths.isEmpty } == true)
        let encrypted = try EncryptedConnectionArchive.seal(snapshot.contents, passphrase: "fixture-backup-pass", version: 2)
        XCTAssertEqual(encrypted[EncryptedConnectionArchive.magic.count], 2)
        for text in ["fixture-connection-password", "fixture-ai-api-key", "PRIVATE KEY", "fixture-key-pass", "password.example.test"] { XCTAssertNil(encrypted.range(of: Data(text.utf8))) }
        let decoded = try EncryptedConnectionArchive.open(encrypted, passphrase: "fixture-backup-pass")
        let (target, restoredVault) = try await environment("target")
        let existing = ConnectionProfile(name: "existing", host: "existing.example.test", username: "fixture")
        XCTAssertTrue(target.upsert(existing))
        let imported = await target.importConnections(decoded)
        XCTAssertTrue(imported)
        XCTAssertEqual(target.value.connections.count, 3); XCTAssertEqual(target.value.connections[0], existing)
        let restoredPassword = try XCTUnwrap(target.value.connections.first { $0.name == password.name })
        let restoredKey = try XCTUnwrap(target.value.connections.first { $0.name == identity.name })
        XCTAssertNotEqual(restoredPassword.id, password.id); XCTAssertNotEqual(restoredKey.managedKeyID, identity.managedKeyID)
        let payload = try await restoredVault.snapshot()
        XCTAssertEqual(payload.passwords[restoredPassword.credentialAccount], "fixture-connection-password")
        XCTAssertEqual(payload.keys[try XCTUnwrap(restoredKey.managedKeyID).uuidString]?.passphrase, "fixture-key-pass")
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: restoredKey.identityFile).deletingLastPathComponent().appendingPathComponent("key").path))
        let aiURL = target.file.url.deletingLastPathComponent().appendingPathComponent("AI/providers.json")
        let ai = try JSONDecoder().decode(AIConfigurationFile.self, from: Data(contentsOf: aiURL))
        let importedProvider = try XCTUnwrap(ai.providers.first)
        XCTAssertNotEqual(importedProvider.id, provider.id); XCTAssertNotEqual(importedProvider.secretReference, provider.secretReference)
        let credentials = try JSONDecoder().decode(AICredentials.self, from: XCTUnwrap(payload.ai[importedProvider.secretReference.uuidString]))
        XCTAssertEqual(credentials.apiKey, "fixture-ai-api-key"); XCTAssertEqual(credentials.headers["X-API-Secret"], "fixture-custom-header")
        XCTAssertEqual(payload.ai["google-oauth-client-" + importedProvider.id.uuidString], Data("fixture-oauth-client".utf8))
        XCTAssertNil(payload.ai[AISecretPolicy.historyAccount]); XCTAssertNil(payload.pendingImport)
    }
    func testV1PasswordBackupRestoresIntoLocalEncryptedVaultAfterRetirement() async throws {
        var catalog = Catalog()
        let original = ConnectionProfile(name: "old-backup", host: "old-backup.example.test", username: "fixture", authentication: .password)
        catalog.connections = [original]
        let contents = ConnectionBackupContents(archive: ConnectionArchive(catalog: catalog), passwords: [.init(connectionID: original.id, value: "fixture-v1-password")])
        let bytes = try EncryptedConnectionArchive.seal(contents, passphrase: "fixture-v1-backup")
        let decoded = try EncryptedConnectionArchive.open(bytes, passphrase: "fixture-v1-backup")
        let (target, vault) = try await environment("v1-target")
        let imported = await target.importConnections(decoded)
        XCTAssertTrue(imported)
        let profile = try XCTUnwrap(target.value.connections.first)
        XCTAssertNotEqual(profile.id, original.id); XCTAssertEqual(profile.authenticationMethod, .password)
        let state = try await vault.snapshot()
        XCTAssertEqual(state.passwords[profile.credentialAccount], "fixture-v1-password")
        let data = try Data(contentsOf: vault.url)
        XCTAssertNil(data.range(of: Data("fixture-v1-password".utf8)))
    }

    func testSelectedBackupOnlyIncludesReferencedPasswordsAndKeys() async throws {
        let (store, vault) = try await environment("source")
        let (password, _, _) = try await seed(store, vault)
        let backup = try await VaultBackupTransaction.snapshot(store: store, ids: [password.id], vault: vault)
        XCTAssertEqual(backup.contents.archive.connections.count, 1)
        XCTAssertEqual(backup.contents.passwords.count, 1); XCTAssertEqual(backup.contents.privateKeys?.count, 0)
        XCTAssertEqual(backup.contents.aiProviders?.count, 1)
        let plain = ConnectionArchive(catalog: store.value)
        XCTAssertTrue(plain.connections.allSatisfy { $0.managedKeyID == nil && $0.identityFile.isEmpty && $0.authenticationMethod == .interactive })
    }

    func testV2RejectsHistoryKeysInvalidBindingsAndWrongBackupPassword() async throws {
        let (store, vault) = try await environment("source"); _ = try await seed(store, vault)
        var contents = try await VaultBackupTransaction.snapshot(store: store, ids: nil, vault: vault).contents
        let encrypted = try EncryptedConnectionArchive.seal(contents, passphrase: "fixture", version: 2)
        XCTAssertThrowsError(try EncryptedConnectionArchive.open(encrypted, passphrase: "incorrect"))
        var tampered = encrypted; tampered[tampered.count - 1] ^= 1
        XCTAssertThrowsError(try EncryptedConnectionArchive.open(tampered, passphrase: "fixture"))
        XCTAssertThrowsError(try EncryptedConnectionArchive.seal(contents, passphrase: "fixture"))
        contents.aiSecrets?[AISecretPolicy.historyAccount] = Data(repeating: 1, count: 32)
        XCTAssertThrowsError(try contents.validate())
        contents.aiSecrets?.removeValue(forKey: AISecretPolicy.historyAccount)
        let originalBindings = contents.keyBindings
        let binding = try XCTUnwrap(contents.keyBindings?.first)
        contents.keyBindings?[binding.key.lowercased()] = binding.value
        XCTAssertThrowsError(try contents.validate())
        contents.keyBindings = originalBindings
        contents.keyBindings?[UUID().uuidString] = contents.privateKeys?.first?.id
        XCTAssertThrowsError(try contents.validate())
    }

    func testImportCancellationLeavesCatalogAndVaultUnchanged() async throws {
        let (source, vault) = try await environment("source"); _ = try await seed(source, vault)
        let contents = try await VaultBackupTransaction.snapshot(store: source, ids: nil, vault: vault).contents
        let (target, targetVault) = try await environment("target")
        let before = try await targetVault.snapshot()
        do { try await VaultBackupTransaction.restore(contents, store: target, vault: targetVault, ifCurrent: { false }); XCTFail() } catch is CancellationError {}
        XCTAssertTrue(target.value.connections.isEmpty)
        let after = try await targetVault.snapshot(); XCTAssertEqual(before, after)
    }

    func testAIConfigurationEditsCannotRaceAnExternalCredentialSnapshot() async throws {
        let (store, vault) = try await environment("source")
        let directory = store.file.url.deletingLastPathComponent().appendingPathComponent("AI", isDirectory: true)
        let ai = AIStore(directory: directory, vault: LocalAISecrets(vault: vault))
        var provider = AIProviderConfiguration(name: "test"); provider.model = "test"
        try AIStore.beginCredentialSnapshot(directory: directory.deletingLastPathComponent().appendingPathComponent("AI"))
        defer { AIStore.endCredentialSnapshot(directory: directory) }
        do { try await ai.save(provider, credentials: AICredentials(apiKey: "fixture-secret"), makeDefault: true); XCTFail() } catch AIError.storageUnavailable {}
        let state = try await vault.snapshot(); XCTAssertTrue(state.ai.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("providers.json").path))
    }

    func testInterruptedImportBeforeCatalogCommitRollsBackOnlyInsertedSecrets() async throws {
        let (store, vault) = try await environment("target")
        let fixtures = SSHKeyLibrary(directory: root.appendingPathComponent("rollback-fixture"))
        let fixture = try fixtures.generate(name: "fixture", algorithm: .ed25519, comment: "fixture", passphrase: "")
        let key = try LocalSSHKeyStorage.readSource(path: fixtures.privateKeyURL(fixture).path, id: UUID(), name: "pending-key", passphrase: "")
        let keyRoot = store.file.url.deletingLastPathComponent().appendingPathComponent("Keys")
        try VaultPublicKeyFiles.install(key, root: keyRoot)
        let before = try store.file.encoded(store.value)
        var after = store.value; after.connections = [ConnectionProfile(name: "pending", host: "pending.example.test", username: "fixture")]
        let afterData = try store.file.encoded(after)
        let journal = VaultImportJournal(catalogBefore: before, catalogAfter: afterData, aiBefore: nil, aiAfter: Data("pending-ai".utf8), insertedPasswordAccounts: ["pending"], insertedAIAccounts: ["pending-ai"], insertedKeyIDs: [key.id.uuidString])
        try await vault.update { $0.passwords = ["pending": "fixture", "unrelated": "preserved"]; $0.ai["pending-ai"] = Data("pending".utf8); $0.keys[key.id.uuidString] = key; $0.pendingImport = journal }
        do { try await vault.update { $0.passwords["racing"] = "must-not-save" }; XCTFail() } catch LocalVaultError.conflict {}
        XCTAssertThrowsError(try LocalSSHKeyStorage(vault: vault).validateMutation())
        let reporter = store.reportError
        var blockedMetadata = false
        store.reportError = { _, _ in blockedMetadata = true }
        XCTAssertFalse(store.modify { $0.connectionFolders.append("must-not-save") })
        XCTAssertTrue(blockedMetadata); XCTAssertTrue(store.value.connectionFolders.isEmpty)
        store.reportError = reporter
        let aiURL = store.file.url.deletingLastPathComponent().appendingPathComponent("AI/providers.json")
        try VaultFileIO.write(Data("pending-ai".utf8), to: aiURL)
        try await VaultBackupTransaction.recover(store: store, vault: vault)
        let payload = try await vault.snapshot()
        XCTAssertEqual(payload.passwords, ["unrelated": "preserved"]); XCTAssertNil(payload.pendingImport)
        XCTAssertNil(payload.keys[key.id.uuidString]); XCTAssertFalse(FileManager.default.fileExists(atPath: keyRoot.appendingPathComponent(key.id.uuidString).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: aiURL.path)); XCTAssertTrue(store.value.connections.isEmpty)
    }

    func testInterruptedImportAfterCatalogCommitRollsForwardOnRestart() async throws {
        let (store, vault) = try await environment("target")
        let before = try store.file.encoded(store.value)
        var after = store.value; after.connections = [ConnectionProfile(name: "committed", host: "committed.example.test", username: "fixture")]
        let afterData = try store.file.encoded(after)
        let journal = VaultImportJournal(catalogBefore: before, catalogAfter: afterData, aiBefore: nil, aiAfter: nil, insertedPasswordAccounts: ["new"], insertedAIAccounts: [], insertedKeyIDs: [])
        try await vault.update { $0.passwords["new"] = "fixture"; $0.pendingImport = journal }
        try store.file.save(after); vault.lock(); try await vault.unlock(password: "fixture-master")
        try await VaultBackupTransaction.recover(store: store, vault: vault)
        let payload = try await vault.snapshot()
        XCTAssertEqual(payload.passwords["new"], "fixture"); XCTAssertNil(payload.pendingImport)
        XCTAssertEqual(store.value.connections, after.connections)
    }

    func testRestoredPrivateKeyAuthenticatesToIsolatedSSHServerWithoutSourceKeyFile() async throws {
        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }
        let port = try fixture.startServer(forceCommand: false)
        let privateURL = fixture.directory.appendingPathComponent("identity")
        let material = try LocalSSHKeyStorage.readSource(path: privateURL.path, id: UUID(), name: "fixture-ssh", passphrase: "")
        let (source, sourceVault) = try await environment("source")
        var profile = ConnectionProfile(name: "fixture-ssh", host: "127.0.0.1", port: port, username: NSUserName(), identityFile: privateURL.path, authentication: .privateKey)
        profile.managedKeyID = material.id
        XCTAssertTrue(source.upsert(profile)); try await sourceVault.update { $0.keys[material.id.uuidString] = material }
        let snapshot = try await source.fullCredentialBackupSnapshot(ids: nil)
        let sealed = try EncryptedConnectionArchive.seal(snapshot.contents, passphrase: "fixture-backup", version: 2)
        let decoded = try EncryptedConnectionArchive.open(sealed, passphrase: "fixture-backup")
        let (target, vault) = try await environment("target")
        let imported = await target.importConnections(decoded); XCTAssertTrue(imported)
        let restored = try XCTUnwrap(target.value.connections.first)
        let payload = try await vault.snapshot(), key = try XCTUnwrap(payload.keys[try XCTUnwrap(restored.managedKeyID).uuidString])
        try FileManager.default.removeItem(at: privateURL)
        sourceVault.lock()
        let hostKey = try String(contentsOf: fixture.directory.appendingPathComponent("host.pub"), encoding: .utf8).split(separator: " ").prefix(2).joined(separator: " ")
        let known = fixture.directory.appendingPathComponent("vault-known-hosts")
        try "[127.0.0.1]:\(port) \(hostKey)\n".write(to: known, atomically: true, encoding: .utf8)
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Docklark").path
        let agent = LocalSSHAgent(executable: executable); defer { agent.close() }
        let identity = try await agent.prepare(key)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-F", "/dev/null", "-o", "UseKeychain=no", "-o", "AddKeysToAgent=no", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=" + known.path] + identity + ["-p", String(port), NSUserName() + "@127.0.0.1", "printf DOCKLARK_VAULT_RESTORED"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run(); let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0); XCTAssertEqual(String(decoding: data, as: UTF8.self), "DOCKLARK_VAULT_RESTORED")
    }
}
