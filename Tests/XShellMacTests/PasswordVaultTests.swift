import Foundation
import SessionCore
import XCTest
@testable import XShellMac

/// Locked test double: fixtures contain disposable values only, never the user's Keychain.
final class MemoryPasswordKeychain: PasswordKeychainBackend, @unchecked Sendable {
    struct State {
        var data: Data?
        var legacy: [String: String] = [:]
        var reads = 0
        var writes = 0
        var legacyReads: [String] = []
        var deleted: [String] = []
        var events: [String] = []
        var mainThreadCalls = 0
        var failRead = false
        var failWrite = false
        var failCleanup = false
        var deniedLegacy: Set<String> = []
        var corruptVerification = false
        var delay: TimeInterval = 0
    }
    private let lock = NSLock()
    private var state = State()
    func configure(_ body: (inout State) -> Void) { lock.lock(); defer { lock.unlock() }; body(&state) }
    func snapshot() -> State { lock.lock(); defer { lock.unlock() }; return state }
    private func call<T>(_ body: (inout State) throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        if Thread.isMainThread { state.mainThreadCalls += 1 }
        return try body(&state)
    }
    func readVault() throws -> Data? {
        try call {
            $0.reads += 1; $0.events.append("read")
            if $0.delay > 0 { Thread.sleep(forTimeInterval: $0.delay) }
            if $0.failRead { throw ConfigurationError("test access denied") }
            if $0.corruptVerification, $0.writes > 0 { return Data("damaged test payload".utf8) }
            return $0.data
        }
    }
    func writeVault(_ data: Data, create: Bool) throws {
        try call {
            if $0.failWrite { throw ConfigurationError("test write failed") }
            guard create == ($0.data == nil) else { throw ConfigurationError("unexpected create/update") }
            $0.writes += 1; $0.events.append("write"); $0.data = data
        }
    }
    func legacyAccounts() throws -> Set<String> { call { Set($0.legacy.keys) } }
    func readLegacy(account: String) throws -> String? {
        try call {
            $0.legacyReads.append(account); $0.events.append("legacy:" + account)
            if $0.deniedLegacy.contains(account) { throw ConfigurationError("test legacy access denied") }
            return $0.legacy[account]
        }
    }
    func deleteLegacy(account: String) throws {
        try call {
            if $0.failCleanup { throw ConfigurationError("test cleanup failed") }
            $0.deleted.append(account); $0.events.append("delete:" + account); $0.legacy.removeValue(forKey: account)
        }
    }
    func seed(_ payload: PasswordVaultPayload) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let data = try encoder.encode(payload)
        configure { $0.data = data }
    }
    func persisted() throws -> PasswordVaultPayload {
        try PropertyListDecoder().decode(PasswordVaultPayload.self, from: XCTUnwrap(snapshot().data))
    }
}

@MainActor
final class PasswordVaultTests: XCTestCase {
    private func rejected<T>(_ work: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await work(); XCTFail("Expected failure", file: file, line: line) } catch {}
    }

    func testConcurrentUnlockReadsOnceAndDoesNotBlockMainActor() async throws {
        let backend = MemoryPasswordKeychain()
        try backend.seed(.init(passwords: ["a": "alpha", "b": "beta"]))
        backend.configure { $0.delay = 0.08 }
        let vault = KeychainPasswords(backend: backend)
        let first = Task { try await vault.password(account: "a") }
        let second = Task { try await vault.password(account: "b") }
        let start = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.07)
        let values = try await [first.value, second.value]
        XCTAssertEqual(values, ["alpha", "beta"])
        _ = try await vault.password(account: "a")
        XCTAssertEqual(backend.snapshot().reads, 1)
        XCTAssertEqual(backend.snapshot().mainThreadCalls, 0)
    }

    func testAddingUpdatingAndDeletingUseOneBinaryVaultAndKeepEmptyVault() async throws {
        let backend = MemoryPasswordKeychain(), vault: KeychainPasswords
        vault = KeychainPasswords(backend: backend)
        try await vault.save("alpha", account: "a")
        try await vault.save("中文🙂 with spaces", account: "b")
        try await vault.save("new-alpha", account: "a")
        XCTAssertEqual(try backend.persisted().passwords, ["a": "new-alpha", "b": "中文🙂 with spaces"])
        XCTAssertTrue(try XCTUnwrap(backend.snapshot().data).starts(with: Data("bplist".utf8)))
        try await vault.remove(account: "a")
        XCTAssertEqual(try backend.persisted().passwords, ["b": "中文🙂 with spaces"])
        try await vault.remove(account: "b")
        XCTAssertTrue(try backend.persisted().passwords.isEmpty)
        XCTAssertEqual(try backend.persisted().handledAccounts, ["a", "b"])
        XCTAssertEqual(backend.snapshot().reads, 1)
    }

    func testConcurrentSavesDoNotLoseOtherConnections() async throws {
        let backend = MemoryPasswordKeychain(), vault: KeychainPasswords
        vault = KeychainPasswords(backend: backend)
        let operations = (0..<30).map { n in Task { try await vault.save("value-\(n)", account: "account-\(n)") } }
        for operation in operations { try await operation.value }
        let saved = try backend.persisted().passwords
        XCTAssertEqual(saved.count, 30)
        for n in 0..<30 { XCTAssertEqual(saved["account-\(n)"], "value-\(n)") }
        XCTAssertEqual(backend.snapshot().reads, 1)
    }

    func testConcurrentDeniedUnlockIsSharedAndDoesNotCreateAnEmptyVault() async throws {
        let backend = MemoryPasswordKeychain()
        try backend.seed(.init(passwords: ["a": "original"]))
        let before = backend.snapshot().data
        backend.configure { $0.failRead = true; $0.delay = 0.04 }
        let vault = KeychainPasswords(backend: backend)
        let attempts = (0..<8).map { _ in Task { try await vault.password(account: "a") } }
        for attempt in attempts { await rejected { try await attempt.value } }
        XCTAssertEqual(backend.snapshot().reads, 1)
        XCTAssertEqual(backend.snapshot().writes, 0)
        XCTAssertEqual(backend.snapshot().data, before)
        backend.configure { $0.failRead = false }
        let password = try await vault.password(account: "a")
        XCTAssertEqual(password, "original")
    }

    func testCorruptOrFutureVersionVaultIsNeverOverwritten() async throws {
        let encoder = PropertyListEncoder()
        for data in [Data("invalid".utf8), try encoder.encode(PasswordVaultPayload(version: 999))] {
            let backend = MemoryPasswordKeychain()
            backend.configure { $0.data = data }
            let vault = KeychainPasswords(backend: backend)
            await rejected { try await vault.save("replacement", account: "a") }
            XCTAssertEqual(backend.snapshot().data, data)
            XCTAssertEqual(backend.snapshot().writes, 0)
        }
    }

    func testFailedWriteKeepsPersistedDataAndMemory() async throws {
        let backend = MemoryPasswordKeychain()
        try backend.seed(.init(passwords: ["a": "original"]))
        let vault = KeychainPasswords(backend: backend)
        _ = try await vault.password(account: "a")
        let before = backend.snapshot().data
        backend.configure { $0.failWrite = true }
        await rejected { try await vault.save("replacement", account: "a") }
        let password = try await vault.password(account: "a")
        XCTAssertEqual(password, "original")
        XCTAssertEqual(backend.snapshot().data, before)
    }

    func testLegacyInspectionUsesAttributesAndConnectionDoesNotReadLegacySecrets() async throws {
        let backend = MemoryPasswordKeychain()
        backend.configure { $0.legacy = ["a": "legacy"] }
        let vault = KeychainPasswords(backend: backend)
        let accounts = try await vault.legacyAccounts()
        XCTAssertEqual(accounts, ["a"])
        XCTAssertEqual(backend.snapshot().reads, 0)
        do {
            _ = try await vault.password(account: "a")
            XCTFail("Unmigrated credentials must require centralized migration")
        } catch PasswordVaultError.migrationRequired {}
        XCTAssertTrue(backend.snapshot().legacyReads.isEmpty)
        XCTAssertTrue(backend.snapshot().deleted.isEmpty)
    }

    func testMigrationVerifiesBeforeDeletingAndDoesNotTouchUnreferencedItems() async throws {
        let backend = MemoryPasswordKeychain()
        backend.configure { $0.legacy = ["a": "alpha", "b": "beta", "unreferenced": "keep"] }
        let vault = KeychainPasswords(backend: backend)
        var progress = PasswordMigrationProgress()
        try await vault.migrate(accounts: ["a", "b"]) { progress = $0 }
        XCTAssertEqual(progress, .init(processed: 2, total: 2))
        XCTAssertEqual(try backend.persisted().passwords, ["a": "alpha", "b": "beta"])
        XCTAssertEqual(backend.snapshot().legacy, ["unreferenced": "keep"])
        let events = backend.snapshot().events
        for account in ["a", "b"] {
            let deletion = try XCTUnwrap(events.firstIndex(of: "delete:" + account))
            XCTAssertEqual(events[deletion - 1], "read")
            XCTAssertEqual(events[deletion - 2], "write")
        }
    }

    func testCancelledMigrationResumesFromDurableProgressInAnotherInstance() async throws {
        let backend = MemoryPasswordKeychain()
        backend.configure { $0.legacy = ["a": "alpha", "b": "beta"] }
        let vault = KeychainPasswords(backend: backend)
        let task = Task {
            try await vault.migrate(accounts: ["a", "b"]) { progress in
                if progress.processed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await rejected { try await task.value }
        XCTAssertEqual(backend.snapshot().legacyReads, ["a"])
        XCTAssertEqual(backend.snapshot().legacy, ["b": "beta"])
        let resumed = KeychainPasswords(backend: backend)
        try await resumed.migrate(accounts: ["a", "b"]) { _ in }
        XCTAssertEqual(backend.snapshot().legacyReads, ["a", "b"])
        XCTAssertEqual(try backend.persisted().passwords, ["a": "alpha", "b": "beta"])
    }

    func testFailedCleanupRetriesWithoutReadingOrOverwritingNewPassword() async throws {
        let backend = MemoryPasswordKeychain()
        backend.configure { $0.legacy = ["a": "old"]; $0.failCleanup = true }
        let vault = KeychainPasswords(backend: backend)
        await rejected { try await vault.migrate(accounts: ["a"]) { _ in } }
        XCTAssertEqual(try backend.persisted().pendingCleanup, ["a"])
        try await vault.save("new", account: "a")
        backend.configure { $0.failCleanup = false }
        let resumed = KeychainPasswords(backend: backend)
        try await resumed.migrate(accounts: ["a"]) { _ in }
        XCTAssertEqual(try backend.persisted().passwords["a"], "new")
        XCTAssertEqual(backend.snapshot().legacyReads, ["a"])
        XCTAssertTrue(try backend.persisted().pendingCleanup.isEmpty)
    }

    func testVerificationFailureKeepsOldItemAndCanRetryWithoutRereadingIt() async throws {
        let backend = MemoryPasswordKeychain()
        backend.configure { $0.legacy = ["a": "old"]; $0.corruptVerification = true }
        let vault = KeychainPasswords(backend: backend)
        await rejected { try await vault.migrate(accounts: ["a"]) { _ in } }
        XCTAssertTrue(backend.snapshot().deleted.isEmpty)
        XCTAssertEqual(backend.snapshot().legacy, ["a": "old"])
        let writes = backend.snapshot().writes
        await rejected { try await vault.save("replacement", account: "a") }
        XCTAssertEqual(backend.snapshot().writes, writes)
        backend.configure { $0.corruptVerification = false }
        try await vault.migrate(accounts: ["a"]) { _ in }
        XCTAssertEqual(backend.snapshot().legacyReads, ["a"])
        XCTAssertEqual(backend.snapshot().deleted, ["a"])
    }

    func testMissingLegacyItemIsCountedButDeniedItemStopsMigration() async throws {
        let backend = MemoryPasswordKeychain()
        backend.configure { $0.legacy = ["denied": "secret", "later": "later"]; $0.deniedLegacy = ["denied"] }
        let vault = KeychainPasswords(backend: backend)
        var progress = PasswordMigrationProgress()
        await rejected {
            try await vault.migrate(accounts: ["missing", "denied", "later"]) { progress = $0 }
        }
        XCTAssertEqual(progress.processed, 1)
        XCTAssertEqual(progress.missing, 1)
        XCTAssertEqual(backend.snapshot().legacyReads, ["missing", "denied"])
        XCTAssertTrue(backend.snapshot().deleted.isEmpty)
    }

    func testDeletedPasswordCannotResurrectFromFailedLegacyCleanup() async throws {
        let backend = MemoryPasswordKeychain()
        try backend.seed(.init(passwords: ["a": "current"]))
        backend.configure { $0.legacy = ["a": "stale"]; $0.failCleanup = true }
        let vault = KeychainPasswords(backend: backend)
        await rejected { try await vault.remove(account: "a") }
        let restarted = KeychainPasswords(backend: backend)
        let password = try await restarted.password(account: "a")
        XCTAssertNil(password)
        backend.configure { $0.failCleanup = false }
        try await restarted.migrate(accounts: []) { _ in }
        XCTAssertTrue(try backend.persisted().passwords.isEmpty)
        XCTAssertTrue(backend.snapshot().legacyReads.isEmpty)
        XCTAssertTrue(backend.snapshot().legacy.isEmpty)
    }
}
