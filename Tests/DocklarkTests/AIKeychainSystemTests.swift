import Foundation
import Security
import SessionCore
import XCTest
@testable import Docklark

private final class IsolatedAIKeychain: @unchecked Sendable {
    let directory: URL
    let keychain: SecKeychain
    private let password = Data("disposable-ai-keychain-test".utf8)
    init() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkAIKeychain-" + UUID().uuidString)
        directory = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var list: CFArray?; try Self.require(SecKeychainCopySearchList(&list))
        guard let list else { throw AIError.storageUnavailable }
        var result: SecKeychain?
        let bytes = Data("disposable-ai-keychain-test".utf8), path = folder.appendingPathComponent("fixture.keychain").path
        let status = bytes.withUnsafeBytes { SecKeychainCreate(path, UInt32($0.count), $0.baseAddress, false, nil, &result) }
        let restored = SecKeychainSetSearchList(list)
        guard status == errSecSuccess, restored == errSecSuccess, let result else {
            if let result { SecKeychainDelete(result) }; try? FileManager.default.removeItem(at: directory); throw AIError.storageUnavailable
        }
        keychain = result
    }
    static func require(_ status: OSStatus) throws { guard status == errSecSuccess else { throw AIError.storageUnavailable } }
    func addLegacy(_ account: String, data: Data) throws {
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SystemAIKeychain.legacyService, kSecAttrAccount as String: account,
            kSecValueData as String: data, kSecUseKeychain as String: keychain, kSecAttrSynchronizable as String: false]
        try Self.require(SecItemAdd(item as CFDictionary, nil))
    }
    func lock() throws { try Self.require(SecKeychainLock(keychain)) }
    func unlock() throws { try password.withUnsafeBytes { try Self.require(SecKeychainUnlock(keychain, UInt32($0.count), $0.baseAddress, true)) } }
    func close() { SecKeychainDelete(keychain); try? FileManager.default.removeItem(at: directory) }
}

@MainActor
final class AIKeychainSystemTests: XCTestCase {
    private func fixture() async throws -> IsolatedAIKeychain {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_TEST_ISOLATED_AI_KEYCHAIN"] == "1", "Opt in to a disposable system-Keychain test.")
        let value = try await Task.detached { try IsolatedAIKeychain() }.value
        addTeardownBlock { await Task.detached { value.close() }.value }; return value
    }
    func testRealKeychainMigrationPreservesDataAndReloadsOneItem() async throws {
        let fixture = try await fixture(), historyKey = Data(repeating: 71, count: 32)
        try await Task.detached {
            try fixture.addLegacy("openai", data: Data("fixture-api".utf8))
            try fixture.addLegacy("oauth", data: Data("fixture-oauth".utf8))
            try fixture.addLegacy(AISecretVaultPayload.historyAccount, data: historyKey)
        }.value
        let backend = SystemAIKeychain(keychain: fixture.keychain, allowsAuthenticationUI: false)
        let vault = AIKeychainVault(backend: backend)
        let initial = try await vault.read("openai"), key = try await vault.historyKey()
        XCTAssertEqual(initial, Data("fixture-api".utf8)); XCTAssertEqual(key, historyKey)
        let raw = try await Task.detached { try backend.readVault() }.value
        XCTAssertTrue(try XCTUnwrap(raw).starts(with: Data("bplist".utf8)))
        XCTAssertEqual(try AISecretVaultPayload.decode(XCTUnwrap(raw)).values.count, 3)
        try await vault.write(Data("fixture-rotated".utf8), account: "openai"); try await vault.remove("oauth")
        let restarted = AIKeychainVault(backend: backend)
        let rotated = try await restarted.read("openai"), deleted = try await restarted.read("oauth"), restoredKey = try await restarted.historyKey()
        XCTAssertEqual(rotated, Data("fixture-rotated".utf8)); XCTAssertNil(deleted); XCTAssertEqual(restoredKey, historyKey)
    }
    func testLockedIsolatedKeychainDeniesColdReadWithoutOverwriteAndWarmCacheStaysReusable() async throws {
        let fixture = try await fixture(), backend = SystemAIKeychain(keychain: fixture.keychain, allowsAuthenticationUI: false)
        let warm = AIKeychainVault(backend: backend)
        try await warm.write(Data("fixture".utf8), account: "one")
        let before = try await Task.detached { try backend.readVault() }.value
        try await Task.detached { try fixture.lock() }.value
        let cached = try await warm.read("one"); XCTAssertEqual(cached, Data("fixture".utf8))
        let cold = AIKeychainVault(backend: backend)
        do { _ = try await cold.read("one"); XCTFail("Locked cold reads must fail without a dialog") } catch {}
        try await Task.detached { try fixture.unlock() }.value
        let after = try await Task.detached { try backend.readVault() }.value
        XCTAssertEqual(before, after)
        let restored = try await cold.read("one"); XCTAssertEqual(restored, Data("fixture".utf8))
    }
    func testNoninteractiveGateRestoresPolicyOnFailureAndSerializesOtherKeychainCalls() async throws {
        _ = try await fixture()
        let first = Task.detached {
            try SystemKeychainAccess.perform(withoutUI: true) {
                var allowed = DarwinBoolean(true)
                try IsolatedAIKeychain.require(SecKeychainGetUserInteractionAllowed(&allowed)); XCTAssertFalse(allowed.boolValue)
                Thread.sleep(forTimeInterval: 0.05)
                throw AIError.invalidConfiguration
            }
        }
        try await Task.sleep(for: .milliseconds(10))
        let second = Task.detached {
            try SystemKeychainAccess.perform {
                var allowed = DarwinBoolean(false)
                try IsolatedAIKeychain.require(SecKeychainGetUserInteractionAllowed(&allowed)); return allowed.boolValue
            }
        }
        do { try await first.value; XCTFail("Expected fixture failure") } catch {}
        let restored = try await second.value; XCTAssertTrue(restored, "SSH 等并发读取不能进入 AI 清理的禁用交互区间")
    }
}
