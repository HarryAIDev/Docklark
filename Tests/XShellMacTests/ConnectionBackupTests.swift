import AppKit
import Foundation
import SessionCore
import XCTest
@testable import XShellMac

final class ConnectionBackupCryptoTests: XCTestCase {
    func testOpensIndependentPythonPlistAndNodeCryptoFixture() throws {
        // Generated with Python plistlib + Node crypto.pbkdf2Sync/createCipheriv, not this codec.
        // Fixed test-only salt/nonce and disposable password; production always uses random bytes.
        let fixture = "RG9ja2xhcmsuY29ubmVjdGlvbi1iYWNrdXAAAQEACSfAAAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGz3yi57yuZXhpbeFo/EDh5NwlU/MPnnBjfPk3s1lZ82HouOtwXjTggCZANPi8aRANTyr3cyyRrRAWKW4fMWzwORGIm2qerzIGbXh902jsqhs7lpj1VeACcriAkTNbLDY1aH3K57UxaQ7qrHnBUrWW84B+s9UAPLaIMm1WIMgptNFzuxgnFpQElbu4mtbcVGrSw1mzhndMZrx3OU8IL/V6v7y38Sw9F9nXUzmqMqjBcUwOqvtt/7vyd+LnhJlUHaA+jZTlF3FMgeeBv4wlciJnI4PVDI8opucr07BS2+LNApemlvFzvAK90eh3SN4XZ2Jm+aVfxrkJ8vAeiA9lEImco4TfSbqKwiQWLNdiJmxALntUCRwDucvxZWnW0pYtTa0U4rITQUqfr2QizgvVm8bXe+5Ya57jAbUU7jhUYG6gi8s7q/FYZObqJX9XC4T97wRQVqBnWNno5iFZxR88BPnhxHsbPPvaQ+slGVKE1pJui/CeGaffxbyvizQ121irHJj1IyiJq8AMrtSbXzjayC8ygT3BxPGVg5zcWDQmGMeH8b/A38xnDZUozIeb+DYhMvcnunHFWjzGGQEU8TA6UgcTfYJEvYravuOYvGrgSs8VnqrTTgqdTqdwlMecLlmFvBHCdxLkpWW9yFJvc5F9QQIOSAxqQtNSwtxRcONgfo="
        let result = try EncryptedConnectionArchive.open(XCTUnwrap(Data(base64Encoded: fixture)), passphrase: "独立 fixture 🙂")
        XCTAssertEqual(result.archive.connections.first?.host, "fixture.example.test")
        XCTAssertEqual(result.passwords.first?.value, "fixture-only-password")
    }
    private func contents() -> ConnectionBackupContents {
        var catalog = Catalog()
        catalog.connections = [ConnectionProfile(name: "fixture host", host: "backup.example.test", username: "tester", authentication: .password)]
        return .init(archive: ConnectionArchive(catalog: catalog), passwords: [.init(connectionID: catalog.connections[0].id, value: "fixture-password-密码")])
    }
    func testRoundTripEncryptsMetadataAndPasswordsAndUsesFreshRandomness() throws {
        let original = contents(), passphrase = " 备份🙂\0 passphrase "
        let first = try EncryptedConnectionArchive.seal(original, passphrase: passphrase)
        let second = try EncryptedConnectionArchive.seal(original, passphrase: passphrase)
        XCTAssertNotEqual(first, second)
        for value in ["backup.example.test", "fixture-password-密码", passphrase] {
            XCTAssertNil(first.range(of: Data(value.utf8)))
        }
        let restored = try EncryptedConnectionArchive.open(first, passphrase: passphrase)
        XCTAssertEqual(restored.archive.connections, original.archive.connections)
        XCTAssertEqual(restored.passwords.first?.connectionID, original.passwords.first?.connectionID)
        XCTAssertEqual(restored.passwords.first?.value, original.passwords.first?.value)
    }
    func testWrongPassphraseAndTamperedSaltNonceCiphertextAndTagAreRejected() throws {
        let data = try EncryptedConnectionArchive.seal(contents(), passphrase: "fixture passphrase")
        XCTAssertThrowsError(try EncryptedConnectionArchive.open(data, passphrase: "wrong"))
        for offset in [EncryptedConnectionArchive.magic.count + 6, EncryptedConnectionArchive.headerSize - 1,
                       EncryptedConnectionArchive.headerSize + 3, data.count - 1] {
            var changed = data; changed[offset] ^= 1
            XCTAssertThrowsError(try EncryptedConnectionArchive.open(changed, passphrase: "fixture passphrase"))
        }
    }
    func testEncryptedArchiveRetainsFolderColorsAndInheritance() throws {
        var catalog = Catalog()
        catalog.connections = [ConnectionProfile(name: "prod", host: "prod.example.test", username: "demo", group: "生产/云")]
        try catalog.setConnectionFolderColor(0xE57373, for: "生产")
        let data = try EncryptedConnectionArchive.seal(.init(archive: ConnectionArchive(catalog: catalog)), passphrase: "test-only")
        let restored = try EncryptedConnectionArchive.open(data, passphrase: "test-only").archive.appending(to: Catalog())
        XCTAssertEqual(restored.connectionFolderColors, catalog.connectionFolderColors)
        XCTAssertEqual(restored.tabColor(for: restored.connections[0]), 0xE57373)
    }
    func testUnsupportedHeadersTruncationAndSizeLimitsAreRejected() throws {
        let data = try EncryptedConnectionArchive.seal(contents(), passphrase: "fixture")
        for offset in [0, EncryptedConnectionArchive.magic.count, EncryptedConnectionArchive.magic.count + 1,
                       EncryptedConnectionArchive.magic.count + 2] {
            var changed = data; changed[offset] ^= 0xff
            XCTAssertThrowsError(try EncryptedConnectionArchive.open(changed, passphrase: "fixture"))
        }
        for count in [0, 10, EncryptedConnectionArchive.headerSize, data.count - 1] {
            XCTAssertThrowsError(try EncryptedConnectionArchive.open(Data(data.prefix(count)), passphrase: "fixture"))
        }
        XCTAssertThrowsError(try EncryptedConnectionArchive.open(Data(repeating: 0, count: EncryptedConnectionArchive.maximumBytes + 1), passphrase: "fixture"))
        XCTAssertThrowsError(try EncryptedConnectionArchive.seal(contents(), passphrase: ""))
        XCTAssertThrowsError(try EncryptedConnectionArchive.open(data, passphrase: ""))
        var catalog = Catalog()
        catalog.connections = (0..<520).map {
            ConnectionProfile(name: "fixture \($0)", host: "example.test", username: "tester",
                              notes: String(repeating: String($0 % 10), count: 16370) + "-\($0)")
        }
        // Distinct valid notes prevent binary-plist string deduplication from hiding the size boundary.
        try catalog.validate()
        XCTAssertThrowsError(try EncryptedConnectionArchive.seal(.init(archive: ConnectionArchive(catalog: catalog)), passphrase: "fixture"))
    }
    func testUnknownDuplicateAndInvalidPasswordsAreRejected() throws {
        let original = contents()
        for records in [original.passwords + original.passwords,
                        [.init(connectionID: UUID(), value: "fixture")],
                        [.init(connectionID: original.archive.connections[0].id, value: "bad\npassword")]] {
            let changed = ConnectionBackupContents(archive: original.archive, passwords: records)
            XCTAssertThrowsError(try changed.validate())
            XCTAssertThrowsError(try EncryptedConnectionArchive.seal(changed, passphrase: "fixture"))
        }
    }
    func testEncryptedFileUsesProtectedWriterAndNeverOverwritesOrFollowsLinks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("backup.docklark")
        let data = try EncryptedConnectionArchive.seal(contents(), passphrase: "fixture")
        try SSHKeyLibrary.exportData(data, to: target)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertThrowsError(try SSHKeyLibrary.exportData(Data("other".utf8), to: target))
        let link = folder.appendingPathComponent("link.docklark")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try SSHKeyLibrary.exportData(data, to: link))
        XCTAssertThrowsError(try SSHKeyLibrary.readRegularFile(link, maximumBytes: EncryptedConnectionArchive.maximumBytes))
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".docklark-export-") })
    }
}

@MainActor
private final class ImportInterceptingVault: PasswordVault {
    let base: KeychainPasswords
    var afterInsertion: (() throws -> Void)?
    var failRollback = false
    init(_ backend: MemoryPasswordKeychain) { base = KeychainPasswords(backend: backend) }
    func password(account: String) async throws -> String? { try await base.password(account: account) }
    func save(_ password: String, account: String) async throws { try await base.save(password, account: account) }
    func remove(account: String) async throws { try await base.remove(account: account) }
    func insertPasswords(_ passwords: [String: String]) async throws -> PasswordVaultInsertion {
        let result = try await base.insertPasswords(passwords)
        try afterInsertion?()
        return result
    }
    func rollbackInsertion(_ insertion: PasswordVaultInsertion) async throws {
        if failRollback { throw PasswordVaultError.verificationFailed }
        try await base.rollbackInsertion(insertion)
    }
}

@MainActor
final class ConnectionBackupStoreTests: XCTestCase {
    private func store(_ passwords: any PasswordVault) throws -> CatalogStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = CatalogStore(url: folder.appendingPathComponent("catalog.json"), passwords: passwords)
        store.reportError = { _, _ in }
        return store
    }
    private func profile(_ name: String = "fixture") -> ConnectionProfile {
        ConnectionProfile(name: name, host: "same.example.test", username: "tester", authentication: .password)
    }
    private func contents(_ profiles: [ConnectionProfile]) -> ConnectionBackupContents {
        var catalog = Catalog(); catalog.connections = profiles
        return .init(archive: ConnectionArchive(catalog: catalog), passwords: profiles.enumerated().map {
            .init(connectionID: $0.element.id, value: "fixture password \($0.offset)")
        })
    }
    private func rejected<T>(_ work: () async throws -> T) async {
        do { _ = try await work(); XCTFail("Expected failure") } catch {}
    }
    func testPlainExportAndLegacyImportNeverAccessTheVault() async throws {
        let backend = MemoryPasswordKeychain(), vault = KeychainPasswords(backend: backend)
        backend.configure { $0.failRead = true }
        let store = try store(vault), a = profile()
        XCTAssertTrue(store.upsert(a))
        store.preparePasswordAccess = { _ in XCTFail("Plain export requested credentials"); return false }
        let result = try await store.connectionExportSnapshot(ids: nil, includePasswords: false)
        let decoded = try ConnectionArchive.decode(result.contents.archive.encoded())
        let imported = await store.importConnections(.init(archive: decoded))
        XCTAssertTrue(imported); XCTAssertTrue(result.contents.passwords.isEmpty)
        XCTAssertEqual(store.value.connections.last?.authenticationMethod, .interactive)
        XCTAssertEqual(backend.snapshot().reads, 0); XCTAssertEqual(backend.snapshot().writes, 0)
    }
    func testEncryptedBackupRoundTripRestoresIntoAnotherVault() async throws {
        let sourceBackend = MemoryPasswordKeychain(), original = profile("round trip")
        try sourceBackend.seed(.init(passwords: [original.credentialAccount: "round trip fixture 密码"]))
        let source = try store(KeychainPasswords(backend: sourceBackend))
        XCTAssertTrue(source.upsert(original))
        let snapshot = try await source.connectionExportSnapshot(ids: nil, includePasswords: true)
        let data = try EncryptedConnectionArchive.seal(snapshot.contents, passphrase: "fixture backup passphrase")
        let url = source.file.url.deletingLastPathComponent().appendingPathComponent("fixture.docklark")
        try SSHKeyLibrary.exportData(data, to: url)
        let restored = try EncryptedConnectionArchive.open(SSHKeyLibrary.readRegularFile(url, maximumBytes: EncryptedConnectionArchive.maximumBytes), passphrase: "fixture backup passphrase")
        let destinationBackend = MemoryPasswordKeychain(), destinationVault = KeychainPasswords(backend: destinationBackend)
        let destination = try store(destinationVault)
        let success = await destination.importConnections(restored)
        XCTAssertTrue(success)
        let imported = try XCTUnwrap(destination.value.connections.first)
        XCTAssertNotEqual(imported.id, original.id)
        XCTAssertEqual(imported.authenticationMethod, .password)
        let password = try await destinationVault.password(account: imported.credentialAccount)
        XCTAssertEqual(password, "round trip fixture 密码")
        XCTAssertEqual(sourceBackend.snapshot().writes, 0)
        XCTAssertEqual(try destination.file.load(), destination.value)
    }
    func testOversizedMergedCatalogFailsBeforeAccessingTheVault() async throws {
        let backend = MemoryPasswordKeychain(), store = try store(KeychainPasswords(backend: backend))
        let note = String(repeating: "x", count: 16370)
        var payload = contents((0..<510).map { index in
            var value = profile("fixture \(index)"); value.notes = note; return value
        })
        // Binary plist deduplication can make the encrypted source small while catalog JSON is too large.
        payload.passwords = Array(payload.passwords.prefix(1))
        let success = await store.importConnections(payload)
        XCTAssertFalse(success); XCTAssertTrue(store.value.connections.isEmpty)
        XCTAssertEqual(backend.snapshot().reads, 0); XCTAssertEqual(backend.snapshot().writes, 0)
    }
    func testSelectedExportExcludesOtherPasswordsAndReportsMissingCredentials() async throws {
        let backend = MemoryPasswordKeychain(), a = profile("a"), b = profile("b"), missing = profile("missing")
        var key = profile("key"); key.authentication = .privateKey; key.identityFile = "/private/fixture-key"
        try backend.seed(.init(passwords: [a.credentialAccount: "alpha", b.credentialAccount: "beta"]))
        let store = try store(KeychainPasswords(backend: backend))
        XCTAssertTrue(store.modify { $0.connections = [a, b, missing, key] })
        var prepared: [String] = []
        store.preparePasswordAccess = { prepared.append($0); return true }
        let result = try await store.connectionExportSnapshot(ids: [a.id, missing.id, key.id], includePasswords: true)
        XCTAssertEqual(Set(prepared), [a.credentialAccount, missing.credentialAccount])
        XCTAssertEqual(result.contents.archive.connections.count, 3)
        XCTAssertTrue(result.contents.archive.connections.allSatisfy { $0.identityFile.isEmpty })
        XCTAssertEqual(result.contents.passwords.map(\.connectionID), [a.id])
        XCTAssertEqual(result.contents.passwords.map(\.value), ["alpha"])
        XCTAssertEqual(result.missingPasswordCount, 1)
    }
    func testExportPreparesMigrationOutsideTheGateAndDeclineAborts() async throws {
        let backend = MemoryPasswordKeychain(), a = profile()
        backend.configure { $0.legacy = [a.credentialAccount: "legacy fixture"] }
        let store = try store(KeychainPasswords(backend: backend)); XCTAssertTrue(store.upsert(a))
        let migration = PasswordMigrationController(store: store)
        migration.confirmMigration = { false }
        store.preparePasswordAccess = { await migration.prepareAccess(account: $0) }
        await rejected { try await store.connectionExportSnapshot(ids: nil, includePasswords: true) }
        XCTAssertTrue(backend.snapshot().legacyReads.isEmpty)
        migration.confirmMigration = { true }
        let result = try await store.connectionExportSnapshot(ids: nil, includePasswords: true)
        XCTAssertEqual(result.contents.passwords.first?.value, "legacy fixture")
        XCTAssertFalse(store.isSavingCredentials)
    }
    func testDeniedVaultAccessAbortsExport() async throws {
        let backend = MemoryPasswordKeychain(); backend.configure { $0.failRead = true }
        let store = try store(KeychainPasswords(backend: backend)); XCTAssertTrue(store.upsert(profile()))
        await rejected { try await store.connectionExportSnapshot(ids: nil, includePasswords: true) }
        XCTAssertFalse(store.isSavingCredentials); XCTAssertEqual(backend.snapshot().writes, 0)
    }
    func testImportRebindsSameEndpointConnectionsAndPreservesExistingPassword() async throws {
        let backend = MemoryPasswordKeychain(), original = profile("original"), a = profile("a"), b = profile("b")
        try backend.seed(.init(passwords: [original.credentialAccount: "existing fixture"]))
        let vault = KeychainPasswords(backend: backend), store = try store(vault)
        XCTAssertTrue(store.upsert(original))
        let success = await store.importConnections(contents([a, b]))
        XCTAssertTrue(success); XCTAssertEqual(store.value.connections.count, 3)
        let first = store.value.connections[1], second = store.value.connections[2]
        XCTAssertNotEqual(first.id, a.id); XCTAssertNotEqual(second.id, b.id); XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.authenticationMethod, .password); XCTAssertEqual(second.authenticationMethod, .password)
        let values = try await [vault.password(account: original.credentialAccount), vault.password(account: first.credentialAccount), vault.password(account: second.credentialAccount)]
        XCTAssertEqual(values, ["existing fixture", "fixture password 0", "fixture password 1"])
        XCTAssertEqual(backend.snapshot().writes, 1)
        XCTAssertFalse(String(decoding: try Data(contentsOf: store.file.url), as: UTF8.self).contains("fixture password"))
    }
    func testMissingPasswordImportsAsInteractiveAndInvalidMappingHasNoSideEffects() async throws {
        let backend = MemoryPasswordKeychain(), store = try store(KeychainPasswords(backend: backend))
        let a = profile("a"), b = profile("b")
        var content = contents([a, b]); content.passwords.removeLast()
        let success = await store.importConnections(content)
        XCTAssertTrue(success)
        XCTAssertEqual(store.value.connections.map(\.authenticationMethod), [.password, .interactive])
        let previous = store.value, vault = try backend.persisted()
        content.passwords.append(.init(connectionID: UUID(), value: "unknown fixture"))
        let failed = await store.importConnections(content)
        XCTAssertFalse(failed); XCTAssertEqual(store.value, previous); XCTAssertEqual(try backend.persisted(), vault)
    }
    func testBatchWriteFailureLeavesCatalogAndVaultUnchanged() async throws {
        let backend = MemoryPasswordKeychain(); try backend.seed(.init(passwords: ["existing": "fixture"]))
        backend.configure { $0.failWrite = true }
        let store = try store(KeychainPasswords(backend: backend))
        let success = await store.importConnections(contents([profile("a"), profile("b")]))
        XCTAssertFalse(success); XCTAssertTrue(store.value.connections.isEmpty)
        XCTAssertEqual(try backend.persisted().passwords, ["existing": "fixture"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.file.url.path))
    }
    func testCatalogWriteFailureRollsBackOnlyInsertedPasswords() async throws {
        let backend = MemoryPasswordKeychain(); try backend.seed(.init(passwords: ["existing": "fixture"]))
        let vault = ImportInterceptingVault(backend), store = try store(vault)
        vault.afterInsertion = { try FileManager.default.createDirectory(at: store.file.url, withIntermediateDirectories: false) }
        let success = await store.importConnections(contents([profile("a"), profile("b")]))
        XCTAssertFalse(success); XCTAssertTrue(store.value.connections.isEmpty)
        XCTAssertEqual(try backend.persisted(), .init(passwords: ["existing": "fixture"]))
        XCTAssertEqual(backend.snapshot().writes, 2)
    }
    func testCancellationAfterInsertionStillCompletesCompensation() async throws {
        let backend = MemoryPasswordKeychain(), vault = ImportInterceptingVault(backend), store = try store(vault)
        vault.afterInsertion = { withUnsafeCurrentTask { $0?.cancel() } }
        let content = contents([profile()])
        let operation = Task { await store.importConnections(content) }
        let success = await operation.value
        XCTAssertFalse(success); XCTAssertTrue(store.value.connections.isEmpty)
        XCTAssertTrue(try backend.persisted().passwords.isEmpty)
        XCTAssertFalse(store.isSavingCredentials)
    }
    func testRollbackFailureIsReportedWithoutExposingSecrets() async throws {
        let backend = MemoryPasswordKeychain(), vault = ImportInterceptingVault(backend), store = try store(vault)
        vault.afterInsertion = { try FileManager.default.createDirectory(at: store.file.url, withIntermediateDirectories: false) }
        vault.failRollback = true
        var messages: [String] = []; store.reportError = { messages.append($0 + $1) }
        let success = await store.importConnections(contents([profile()]))
        XCTAssertFalse(success); XCTAssertTrue(store.value.connections.isEmpty)
        XCTAssertEqual(messages.count, 1); XCTAssertTrue(messages[0].contains(L10n.text("connection_backup.rollback_failed")))
        XCTAssertFalse(messages[0].contains("fixture password"))
    }
    func testClosedWindowBeforeImportDoesNotReadOrWriteCredentials() async throws {
        let backend = MemoryPasswordKeychain(), store = try store(KeychainPasswords(backend: backend))
        let success = await store.importConnections(contents([profile()]), ifCurrent: { false })
        XCTAssertFalse(success); XCTAssertEqual(backend.snapshot().reads, 0); XCTAssertEqual(backend.snapshot().writes, 0)
    }
    func testBatchConflictFailsBeforeAnyWriteAndRollbackPreservesLaterUnrelatedWrites() async throws {
        let backend = MemoryPasswordKeychain(); try backend.seed(.init(passwords: ["existing": "fixture"]))
        let vault = KeychainPasswords(backend: backend)
        await rejected { try await vault.insertPasswords(["new": "new fixture", "existing": "replacement fixture"]) }
        XCTAssertEqual(backend.snapshot().writes, 0)
        let insertion = try await vault.insertPasswords(["new": "new fixture"])
        try await vault.save("later fixture", account: "later")
        try await vault.rollbackInsertion(insertion)
        XCTAssertEqual(try backend.persisted().passwords, ["existing": "fixture", "later": "later fixture"])
    }
}
