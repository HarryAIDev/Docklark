import Foundation
import XCTest
import SessionCore
@testable import Docklark

final class MemoryAIKeychain: AIKeychainBackend, @unchecked Sendable {
    struct State {
        var data: Data?
        var legacy: [String: Data] = [:]
        var reads = 0, writes = 0, enumerations = 0, legacyReads = 0, deletes = 0, mainThreadCalls = 0
        var delay: TimeInterval = 0
        var denyRead = false, failVerification = false, failCleanup = false, failCreate = false
        var deniedLegacy: String?
    }
    private let lock = NSLock()
    private var state = State()
    func configure(_ action: (inout State) -> Void) { lock.withLock { action(&state) } }
    func snapshot() -> State { lock.withLock { state } }
    func seed(_ payload: AISecretVaultPayload) throws { let data = try payload.encode(); configure { $0.data = data } }
    func readVault() throws -> Data? {
        let value = lock.withLock { state.reads += 1; if Thread.isMainThread { state.mainThreadCalls += 1 }; return state }
        if value.delay > 0 { Thread.sleep(forTimeInterval: value.delay) }
        if value.denyRead || (value.failVerification && value.writes > 0) { throw AIError.storageUnavailable }
        return value.data
    }
    func writeVault(_ data: Data, create: Bool) throws {
        try lock.withLock {
            if Thread.isMainThread { state.mainThreadCalls += 1 }
            guard create ? state.data == nil && !state.failCreate : state.data != nil else { throw AIError.storageUnavailable }
            state.writes += 1; state.data = data
        }
    }
    func legacyAccounts() throws -> Set<String> { lock.withLock { state.enumerations += 1; return Set(state.legacy.keys) } }
    func readLegacy(_ account: String) throws -> Data? {
        try lock.withLock { state.legacyReads += 1; if state.deniedLegacy == account { throw AIError.storageUnavailable }; return state.legacy[account] }
    }
    func removeLegacyWithoutUI(_ account: String) -> Bool {
        lock.withLock { state.deletes += 1; if state.failCleanup { return false }; state.legacy[account] = nil; return true }
    }
}

@MainActor
final class AIKeychainVaultTests: XCTestCase {
    private let history = Data(repeating: 73, count: 32)
    private func seeded() throws -> MemoryAIKeychain {
        let backend = MemoryAIKeychain()
        try backend.seed(.init(values: ["openai": Data("fixture-openai".utf8), "kimi": Data("fixture-kimi".utf8), AISecretVaultPayload.historyAccount: history]))
        return backend
    }
    private func rejected(_ action: () async throws -> Void) async {
        do { try await action(); XCTFail("Expected rejection") } catch {}
    }
    func testConcurrentFirstReadsMigrateOnceAndPreserveHistoryKeyWithoutBlockingUI() async throws {
        let backend = MemoryAIKeychain()
        backend.configure { $0.delay = 0.05; $0.legacy = ["openai": Data("fixture-openai".utf8), "oauth-client": Data("fixture-oauth".utf8), AISecretVaultPayload.historyAccount: history] }
        let vault = AIKeychainVault(backend: backend)
        let reads = (0..<12).map { _ in Task { try await vault.read("openai") } }
        let started = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .milliseconds(10)); XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 0.05)
        for task in reads { let value = try await task.value; XCTAssertEqual(value, Data("fixture-openai".utf8)) }
        let key = try await vault.historyKey(); XCTAssertEqual(key, history)
        let oauth = try await vault.read("oauth-client"); XCTAssertEqual(oauth, Data("fixture-oauth".utf8))
        let s = backend.snapshot(); XCTAssertEqual(s.reads, 2); XCTAssertEqual(s.writes, 1); XCTAssertEqual(s.legacyReads, 3)
        XCTAssertTrue(s.legacy.isEmpty); XCTAssertEqual(s.mainThreadCalls, 0)
        XCTAssertTrue(try XCTUnwrap(s.data).starts(with: Data("bplist".utf8)))
    }
    func testProviderSwitchesAndHistoryUseOneCachedUnlock() async throws {
        let backend = try seeded(), vault = AIKeychainVault(backend: backend)
        for _ in 0..<20 {
            let first = try await vault.read("openai"), second = try await vault.read("kimi"), key = try await vault.historyKey()
            XCTAssertEqual(first, Data("fixture-openai".utf8)); XCTAssertEqual(second, Data("fixture-kimi".utf8)); XCTAssertEqual(key, history)
        }
        XCTAssertEqual(backend.snapshot().reads, 1); XCTAssertEqual(backend.snapshot().enumerations, 1); XCTAssertEqual(backend.snapshot().writes, 0)
    }
    func testConcurrentWritesAndHistoryGenerationDoNotLoseSecretsOrGenerateDifferentKeys() async throws {
        let backend = MemoryAIKeychain()
        let shared = AIKeychainVault(backend: backend)
        let writes = (0..<30).map { n in Task { try await shared.write(Data("value-\(n)".utf8), account: "provider-\(n)") } }
        let keys = (0..<12).map { _ in Task { try await shared.historyKey() } }
        for task in writes { try await task.value }
        var generated = Set<Data>(); for task in keys { generated.insert(try await task.value) }
        XCTAssertEqual(generated.count, 1)
        let payload = try AISecretVaultPayload.decode(XCTUnwrap(backend.snapshot().data)); XCTAssertEqual(payload.values.count, 31)
        for n in 0..<30 { XCTAssertEqual(payload.values["provider-\(n)"], Data("value-\(n)".utf8)) }
    }
    func testDeniedConcurrentUnlockDoesNotCreateOrOverwriteVaultAndCanBeRetried() async throws {
        let backend = try seeded(), before = backend.snapshot().data
        backend.configure { $0.denyRead = true; $0.delay = 0.05 }
        let vault = AIKeychainVault(backend: backend), attempts = (0..<8).map { _ in Task { try await vault.read("openai") } }
        for task in attempts { await rejected { _ = try await task.value } }
        XCTAssertEqual(backend.snapshot().reads, 1); XCTAssertEqual(backend.snapshot().writes, 0); XCTAssertEqual(backend.snapshot().data, before)
        backend.configure { $0.denyRead = false; $0.delay = 0 }
        let value = try await vault.read("openai"); XCTAssertEqual(value, Data("fixture-openai".utf8))
    }
    func testInterruptedLegacyMigrationKeepsEveryOriginalAndCommitsOnlyAfterAllReadsSucceed() async throws {
        let backend = MemoryAIKeychain()
        backend.configure { $0.legacy = ["a": Data("a".utf8), "b": Data("b".utf8), AISecretVaultPayload.historyAccount: history]; $0.deniedLegacy = "b" }
        let vault = AIKeychainVault(backend: backend)
        await rejected { _ = try await vault.read("a") }
        XCTAssertNil(backend.snapshot().data); XCTAssertEqual(backend.snapshot().legacy.count, 3); XCTAssertEqual(backend.snapshot().writes, 0); XCTAssertEqual(backend.snapshot().deletes, 0)
        backend.configure { $0.deniedLegacy = nil }
        let value = try await vault.read("b"), key = try await vault.historyKey()
        XCTAssertEqual(value, Data("b".utf8)); XCTAssertEqual(key, history); XCTAssertTrue(backend.snapshot().legacy.isEmpty)
    }
    func testCorruptFutureAndInvalidHistoryPayloadsNeverOverwriteOrDeleteOriginals() async throws {
        let future = AISecretVaultPayload(version: 2, values: ["a": Data("a".utf8)])
        for data in [Data("corrupt".utf8), try PropertyListEncoder().encode(future)] {
            let backend = MemoryAIKeychain(); backend.configure { $0.data = data; $0.legacy = ["a": Data("old".utf8)] }
            let vault = AIKeychainVault(backend: backend); await rejected { _ = try await vault.read("a") }
            XCTAssertEqual(backend.snapshot().data, data); XCTAssertEqual(backend.snapshot().writes, 0); XCTAssertEqual(backend.snapshot().deletes, 0)
        }
        let backend = MemoryAIKeychain(); backend.configure { $0.legacy = [AISecretVaultPayload.historyAccount: Data([1, 2])] }
        let vault = AIKeychainVault(backend: backend); await rejected { _ = try await vault.historyKey() }
        XCTAssertNil(backend.snapshot().data); XCTAssertEqual(backend.snapshot().deletes, 0)
    }
    func testFailedReadBackKeepsLegacyThenReloadsCommittedVaultWithoutRereadingOldSecrets() async throws {
        let backend = MemoryAIKeychain(); backend.configure { $0.legacy = ["a": Data("secret".utf8)]; $0.failVerification = true }
        let vault = AIKeychainVault(backend: backend); await rejected { _ = try await vault.read("a") }
        XCTAssertEqual(backend.snapshot().deletes, 0); XCTAssertEqual(backend.snapshot().legacy.count, 1)
        backend.configure { $0.failVerification = false }
        let value = try await vault.read("a"); XCTAssertEqual(value, Data("secret".utf8))
        XCTAssertEqual(backend.snapshot().legacyReads, 1); XCTAssertTrue(backend.snapshot().legacy.isEmpty)
    }
    func testFailedNoninteractiveCleanupAndDeletionCannotResurrectAnOldSecret() async throws {
        let backend = MemoryAIKeychain(); backend.configure { $0.legacy = ["a": Data("old".utf8)]; $0.failCleanup = true }
        let first = AIKeychainVault(backend: backend); _ = try await first.read("a"); try await first.remove("a")
        let restarted = AIKeychainVault(backend: backend), value = try await restarted.read("a")
        XCTAssertNil(value); XCTAssertEqual(backend.snapshot().legacyReads, 1); XCTAssertEqual(backend.snapshot().legacy.count, 1)
        try await restarted.write(Data("new".utf8), account: "a")
        let again = AIKeychainVault(backend: backend), rotated = try await again.read("a"); XCTAssertEqual(rotated, Data("new".utf8))
    }
    func testCreationConflictDoesNotFallBackToUpdatingAnotherVault() async throws {
        let backend = MemoryAIKeychain(); backend.configure { $0.failCreate = true; $0.legacy = ["a": Data("old".utf8)] }
        let vault = AIKeychainVault(backend: backend); await rejected { _ = try await vault.read("a") }
        XCTAssertEqual(backend.snapshot().writes, 0); XCTAssertEqual(backend.snapshot().deletes, 0); XCTAssertNil(backend.snapshot().data)
    }
    func testCancelledReaderDoesNotCancelSharedUnlockForAnotherReader() async throws {
        let backend = try seeded(); backend.configure { $0.delay = 0.05 }
        let vault = AIKeychainVault(backend: backend)
        let first = Task { try await vault.read("openai") }, second = Task { try await vault.read("kimi") }
        try await Task.sleep(for: .milliseconds(10)); first.cancel()
        await rejected { _ = try await first.value }
        let value = try await second.value; XCTAssertEqual(value, Data("fixture-kimi".utf8)); XCTAssertEqual(backend.snapshot().reads, 1)
    }
}
