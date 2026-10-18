import Foundation
import Security
import SessionCore
import XCTest
@testable import XShellMac

/// Opt-in integration fixture. Every query is restricted to a disposable keychain.
/// The user's login keychain and its items are never queried or modified.
private final class IsolatedPasswordKeychain: @unchecked Sendable {
    let directory: URL
    let keychain: SecKeychain
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkKeychainTest-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var originalSearchList: CFArray?
        try Self.require(SecKeychainCopySearchList(&originalSearchList))
        guard let originalSearchList else { throw ConfigurationError("Missing keychain search list") }
        var result: SecKeychain?
        let password = Data("disposable-fixture-password".utf8)
        let path = directory.appendingPathComponent("fixture.keychain").path
        let status = password.withUnsafeBytes {
            SecKeychainCreate(path, UInt32($0.count), $0.baseAddress, false, nil, &result)
        }
        // Creation may add a keychain to the search list; restore it immediately.
        let restored = SecKeychainSetSearchList(originalSearchList)
        guard status == errSecSuccess, restored == errSecSuccess, let result else {
            if let result { SecKeychainDelete(result) }
            try? FileManager.default.removeItem(at: directory)
            throw ConfigurationError("Isolated keychain setup failed: \(status), \(restored)")
        }
        keychain = result
    }
    static func require(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw ConfigurationError("Isolated keychain status: \(status)") }
    }
    func addLegacy(account: String, password: String) throws {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SystemPasswordKeychain.legacyService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: Data(password.utf8),
            kSecUseKeychain as String: keychain
        ]
        try Self.require(SecItemAdd(item as CFDictionary, nil))
    }
    func close() {
        SecKeychainDelete(keychain)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
final class PasswordKeychainSystemTests: XCTestCase {
    func testSystemBackendMigrationAndSubsequentUpdatesInIsolatedKeychain() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_TEST_ISOLATED_KEYCHAIN"] == "1",
                          "Opt in to a disposable system-Keychain integration test.")
        let fixture = try await Task.detached { try IsolatedPasswordKeychain() }.value
        addTeardownBlock { await Task.detached { fixture.close() }.value }
        try await Task.detached {
            try fixture.addLegacy(account: "test-a", password: "disposable-alpha")
            try fixture.addLegacy(account: "test-b", password: "临时测试🙂")
        }.value
        let backend = SystemPasswordKeychain(keychain: fixture.keychain)
        let vault = KeychainPasswords(backend: backend)
        let legacy = try await vault.legacyAccounts()
        XCTAssertEqual(legacy, ["test-a", "test-b"])
        try await vault.migrate(accounts: ["test-a", "test-b"]) { _ in }
        let remaining = try await vault.legacyAccounts()
        XCTAssertTrue(remaining.isEmpty)
        try await vault.save("disposable-new", account: "test-c")
        try await vault.save("disposable-changed", account: "test-a")
        try await vault.remove(account: "test-b")
        let restarted = KeychainPasswords(backend: backend)
        let a = try await restarted.password(account: "test-a")
        let b = try await restarted.password(account: "test-b")
        let c = try await restarted.password(account: "test-c")
        XCTAssertEqual(a, "disposable-changed")
        XCTAssertNil(b)
        XCTAssertEqual(c, "disposable-new")
        try await restarted.remove(account: "test-a")
        try await restarted.remove(account: "test-c")
        let empty = KeychainPasswords(backend: backend)
        let deleted = try await empty.password(account: "test-a")
        XCTAssertNil(deleted)
    }
}
