#if DOCKLARK_LEGACY_CREDENTIAL_MIGRATION || DEBUG
import Foundation
import CryptoKit
import Security
import SessionCore

protocol AIKeychainBackend: AnyObject, Sendable {
    func readVault() throws -> Data?
    func writeVault(_ data: Data, create: Bool) throws
    func legacyAccounts() throws -> Set<String>
    func readLegacy(_ account: String) throws -> Data?
    /// Cleanup must never display another authorization dialog.
    func removeLegacyWithoutUI(_ account: String) -> Bool
}

final class SystemAIKeychain: AIKeychainBackend, @unchecked Sendable {
    static let service = "com.docklark.ai-secret-vault"
    static let legacyService = "com.docklark.ai-secrets"
    private let keychain: SecKeychain?
    private let allowsAuthenticationUI: Bool
    init(keychain: SecKeychain? = nil, allowsAuthenticationUI: Bool = true) {
        self.keychain = keychain; self.allowsAuthenticationUI = allowsAuthenticationUI
    }
    private func query(_ service: String, account: String? = nil, adding: Bool = false) -> [String: Any] {
        var value: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrSynchronizable as String: false]
        if let account { value[kSecAttrAccount as String] = account }
        if let keychain { value[adding ? kSecUseKeychain as String : kSecMatchSearchList as String] = adding ? keychain : [keychain] }
        return value
    }
    private func read(_ service: String, account: String) throws -> Data? {
        var request = query(service, account: account)
        request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = try SystemKeychainAccess.perform(withoutUI: !allowsAuthenticationUI) { SecItemCopyMatching(request as CFDictionary, &result) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AIError.storageUnavailable }
        return data
    }
    func readVault() throws -> Data? { try read(Self.service, account: "default") }
    func writeVault(_ data: Data, create: Bool) throws {
        let status: OSStatus
        if create {
            var item = query(Self.service, account: "default", adding: true)
            item[kSecValueData as String] = data; item[kSecAttrLabel as String] = "Docklark AI 密钥库"
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = try SystemKeychainAccess.perform(withoutUI: !allowsAuthenticationUI) { SecItemAdd(item as CFDictionary, nil) }
        } else {
            status = try SystemKeychainAccess.perform(withoutUI: !allowsAuthenticationUI) { SecItemUpdate(query(Self.service, account: "default") as CFDictionary, [kSecValueData as String: data] as CFDictionary) }
        }
        // A duplicate or external deletion must not become an overwrite/recreation.
        guard status == errSecSuccess else { throw AIError.storageUnavailable }
    }
    func legacyAccounts() throws -> Set<String> {
        var request = query(Self.legacyService)
        request[kSecReturnAttributes as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = try SystemKeychainAccess.perform(withoutUI: !allowsAuthenticationUI) { SecItemCopyMatching(request as CFDictionary, &result) }
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [[String: Any]], rows.count <= 4096 else { throw AIError.storageUnavailable }
        let accounts = rows.compactMap { $0[kSecAttrAccount as String] as? String }
        guard accounts.count == rows.count, Set(accounts).count == rows.count else { throw AIError.secretVaultMigration }
        return Set(accounts)
    }
    func readLegacy(_ account: String) throws -> Data? { try read(Self.legacyService, account: account) }
    func removeLegacyWithoutUI(_ account: String) -> Bool {
        let request = query(Self.legacyService, account: account)
        guard let status = try? SystemKeychainAccess.perform(withoutUI: true, { SecItemDelete(request as CFDictionary) }) else { return false }
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// This binary payload is stored only inside one Keychain item, never in a file.
struct AISecretVaultPayload: Codable, Equatable, Sendable {
    var version = 1
    var values: [String: Data] = [:]
    var handledAccounts: Set<String> = []
    static let historyAccount = "history-key-v1"
    static let maximumBytes = 8 * 1024 * 1024
    static func validAccount(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 512 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    func validate() throws {
        guard version == 1, values.count <= 4096, handledAccounts.count <= 65536,
              values.allSatisfy({ Self.validAccount($0.key) && $0.value.count <= 256 * 1024 }),
              handledAccounts.allSatisfy(Self.validAccount),
              values[Self.historyAccount].map({ $0.count == 32 }) != false else { throw AIError.storageUnavailable }
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw AIError.storageUnavailable }
        let payload = try PropertyListDecoder().decode(Self.self, from: data); try payload.validate(); return payload
    }
    func encode() throws -> Data {
        try validate(); let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let data = try encoder.encode(self); guard data.count <= Self.maximumBytes else { throw AIError.storageUnavailable }; return data
    }
}

/// All mutable state and Security calls are confined to this private queue.
private final class AISecretVaultWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.docklark.ai-secret-vault", qos: .userInitiated)
    private let backend: any AIKeychainBackend
    private var payload: AISecretVaultPayload?
    private var exists = false
    init(backend: any AIKeychainBackend) { self.backend = backend }
    func load() throws {
        guard payload == nil else { return }
        let data = try backend.readVault()
        let original = try data.map(AISecretVaultPayload.decode) ?? AISecretVaultPayload()
        let accounts = try backend.legacyAccounts()
        var next = original
        do {
            for account in accounts.sorted() where !next.handledAccounts.contains(account) {
                guard AISecretVaultPayload.validAccount(account), let secret = try backend.readLegacy(account), secret.count <= 256 * 1024,
                      next.values[account].map({ $0 == secret }) != false else { throw AIError.secretVaultMigration }
                next.values[account] = secret; next.handledAccounts.insert(account)
            }
            try next.validate()
        } catch { throw AIError.secretVaultMigration }
        exists = data != nil
        if data == nil || next != original { try commit(next) }
        else { payload = original }
        // No old entry is removed until the complete new vault was read back.
        // Failed cleanup is harmless: tombstones prevent fallback/resurrection.
        for account in accounts where next.handledAccounts.contains(account) { _ = backend.removeLegacyWithoutUI(account) }
    }
    private func commit(_ next: AISecretVaultPayload) throws {
        do {
            try backend.writeVault(next.encode(), create: !exists)
            exists = true
            guard let data = try backend.readVault(), try AISecretVaultPayload.decode(data) == next else { throw AIError.storageUnavailable }
            payload = next
        } catch { payload = nil; throw error }
    }
    func read(_ account: String) throws -> Data? {
        guard let payload, AISecretVaultPayload.validAccount(account) else { throw AIError.storageUnavailable }
        return payload.values[account]
    }
    func write(_ data: Data?, account: String) throws {
        guard var next = payload, AISecretVaultPayload.validAccount(account) else { throw AIError.storageUnavailable }
        next.values[account] = data; next.handledAccounts.insert(account)
        try commit(next)
    }
    func historyKey() throws -> Data {
        guard let payload else { throw AIError.storageUnavailable }
        if let key = payload.values[AISecretVaultPayload.historyAccount] { return key }
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try write(key, account: AISecretVaultPayload.historyAccount); return key
    }
}

actor AIKeychainVault: AISecretVault {
    static let shared = AIKeychainVault()
    static let service = SystemAIKeychain.service
    private let worker: AISecretVaultWorker
    private var loading: Task<Void, Error>?
    init(backend: any AIKeychainBackend = SystemAIKeychain()) { worker = AISecretVaultWorker(backend: backend) }
    private func perform<T: Sendable>(_ operation: @escaping @Sendable (AISecretVaultWorker) throws -> T) async throws -> T {
        let worker = worker
        return try await withCheckedThrowingContinuation { continuation in
            worker.queue.async { continuation.resume(with: Result { try operation(worker) }) }
        }
    }
    private func unlock() async throws {
        if let loading { try await loading.value; return }
        let task = Task { try await perform { try $0.load() } }; loading = task
        defer { loading = nil }; try await task.value
    }
    func read(_ account: String) async throws -> Data? {
        try await unlock(); try Task.checkCancellation(); return try await perform { try $0.read(account) }
    }
    func write(_ data: Data, account: String) async throws {
        try await unlock(); try Task.checkCancellation(); try await perform { try $0.write(data, account: account) }
    }
    func remove(_ account: String) async throws {
        try await unlock(); try Task.checkCancellation(); try await perform { try $0.write(nil, account: account) }
    }
    func historyKey() async throws -> Data {
        try await unlock(); try Task.checkCancellation(); return try await perform { try $0.historyKey() }
    }
}

#endif
