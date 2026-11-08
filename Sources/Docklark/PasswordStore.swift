import Foundation
import Security
import SessionCore

/// A transient edit result; deliberately not Codable and never written to catalog.json.
struct ConnectionEdit {
    let profile: ConnectionProfile
    let password: String?
    let connectAfterSave: Bool
    init(profile: ConnectionProfile, password: String?, connectAfterSave: Bool = false) {
        self.profile = profile; self.password = password; self.connectAfterSave = connectAfterSave
    }
}

struct PasswordMigrationProgress: Equatable, Sendable {
    var processed = 0
    var total = 0
    var missing = 0
    var pendingCleanup = 0
}

enum PasswordVaultError: Error, LocalizedError {
    case invalidFormat, verificationFailed, migrationRequired, batchUnavailable, insertionConflict
    var errorDescription: String? {
        switch self {
        case .invalidFormat: L10n.text("password_vault.invalid_format")
        case .verificationFailed: L10n.text("password_vault.verification_failed")
        case .migrationRequired: L10n.text("password_vault.migration_required")
        case .batchUnavailable: L10n.text("connection_backup.batch_unavailable")
        case .insertionConflict: L10n.text("connection_backup.credential_conflict")
        }
    }
}

/// Compensation touches only this insertion, never restores a stale copy of the whole vault.
struct PasswordVaultInsertion: Sendable {
    let passwords: [String: String]
}

@MainActor
protocol PasswordVault {
    func password(account: String) async throws -> String?
    func save(_ password: String, account: String) async throws
    func remove(account: String) async throws
    func insertPasswords(_ passwords: [String: String]) async throws -> PasswordVaultInsertion
    func rollbackInsertion(_ insertion: PasswordVaultInsertion) async throws
    /// Attributes only: never requests legacy secret data.
    func legacyAccounts() async throws -> Set<String>
    func migrate(accounts: [String], progress: @escaping @MainActor (PasswordMigrationProgress) -> Void) async throws
}

extension PasswordVault {
    // Preview/test vaults without a batch implementation must fail before writing anything.
    func insertPasswords(_ passwords: [String: String]) async throws -> PasswordVaultInsertion { throw PasswordVaultError.batchUnavailable }
    func rollbackInsertion(_ insertion: PasswordVaultInsertion) async throws { throw PasswordVaultError.batchUnavailable }
    func legacyAccounts() async throws -> Set<String> { [] }
    func migrate(accounts: [String], progress: @escaping @MainActor (PasswordMigrationProgress) -> Void) async throws {}
}

/// FIFO exclusion across suspension points. MainActor isolation alone is not a transaction.
@MainActor
final class PasswordOperationLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { locked = false }
        else { waiters.removeFirst().resume() }
    }
}

/// Implementations are used only on PasswordVaultWorker's private serial queue.
protocol PasswordKeychainBackend: AnyObject, Sendable {
    func readVault() throws -> Data?
    func writeVault(_ data: Data, create: Bool) throws
    func legacyAccounts() throws -> Set<String>
    func readLegacy(account: String) throws -> String?
    func deleteLegacy(account: String) throws
}

final class SystemPasswordKeychain: PasswordKeychainBackend, @unchecked Sendable {
    static let service = "com.docklark.ssh-password-vault"
    static let legacyService = "com.docklark.ssh-password"
    /// A restricted keychain is injected only by isolated integration tests.
    private let keychain: SecKeychain?
    init(keychain: SecKeychain? = nil) { self.keychain = keychain }
    private func query(service: String, account: String? = nil, adding: Bool = false) -> [String: Any] {
        var result: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrSynchronizable as String: false]
        if let account { result[kSecAttrAccount as String] = account }
        if let keychain {
            if adding { result[kSecUseKeychain as String] = keychain }
            else { result[kSecMatchSearchList as String] = [keychain] }
        }
        return result
    }
    private func failure(_ status: OSStatus) -> ConfigurationError {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? L10n.text("password_store.system_error", "\(status)")
        return ConfigurationError(L10n.text("password_store.unable_to_access_macos_keychain_unlock_your_login_keychain", detail))
    }
    private func read(service: String, account: String) throws -> Data? {
        var request = query(service: service, account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = try SystemKeychainAccess.perform { SecItemCopyMatching(request as CFDictionary, &result) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw failure(status) }
        guard let data = result as? Data else { throw PasswordVaultError.invalidFormat }
        return data
    }
    func readVault() throws -> Data? { try read(service: Self.service, account: "default") }
    func writeVault(_ data: Data, create: Bool) throws {
        let request = query(service: Self.service, account: "default")
        let status: OSStatus
        if create {
            var item = query(service: Self.service, account: "default", adding: true)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Docklark SSH 密码库"
            status = try SystemKeychainAccess.perform { SecItemAdd(item as CFDictionary, nil) }
        } else {
            status = try SystemKeychainAccess.perform { SecItemUpdate(request as CFDictionary, [kSecValueData as String: data] as CFDictionary) }
        }
        // Do not turn an unexpected duplicate/deletion into an overwrite/recreation.
        guard status == errSecSuccess else { throw failure(status) }
    }
    func legacyAccounts() throws -> Set<String> {
        var request = query(service: Self.legacyService)
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = try SystemKeychainAccess.perform { SecItemCopyMatching(request as CFDictionary, &result) }
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw failure(status) }
        guard let items = result as? [[String: Any]] else { throw PasswordVaultError.invalidFormat }
        return Set(items.compactMap { $0[kSecAttrAccount as String] as? String })
    }
    func readLegacy(account: String) throws -> String? {
        guard let data = try read(service: Self.legacyService, account: account) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else { throw PasswordVaultError.invalidFormat }
        try SSHPasswordPolicy.validate(value)
        return value
    }
    func deleteLegacy(account: String) throws {
        let status = try SystemKeychainAccess.perform { SecItemDelete(query(service: Self.legacyService, account: account) as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }
}

/// Encoded only into a Keychain item's value, never a standalone file.
struct PasswordVaultPayload: Codable, Equatable, Sendable {
    var version = 1
    var passwords: [String: String] = [:]
    /// Includes explicit deletions, so an old leftover item cannot resurrect a password.
    var handledAccounts: Set<String> = []
    var pendingCleanup: Set<String> = []
}

/// Mutable state is confined to queue; no Security calls execute on the main thread.
private final class PasswordVaultWorker: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.docklark.password-vault")
    let backend: any PasswordKeychainBackend
    var payload: PasswordVaultPayload?
    var pendingCleanupCount = 0
    var exists = false
    init(backend: any PasswordKeychainBackend) { self.backend = backend }
    func load() throws {
        guard payload == nil else { return }
        if let data = try backend.readVault() {
            payload = try decode(data); pendingCleanupCount = payload!.pendingCleanup.count; exists = true
        } else { payload = PasswordVaultPayload(); exists = false }
    }
    private func decode(_ data: Data) throws -> PasswordVaultPayload {
        guard let value = try? PropertyListDecoder().decode(PasswordVaultPayload.self, from: data),
              value.version == 1, value.pendingCleanup.isSubset(of: value.handledAccounts),
              value.passwords.allSatisfy({ !$0.key.isEmpty && (try? SSHPasswordPolicy.validate($0.value)) != nil }) else {
            throw PasswordVaultError.invalidFormat
        }
        return value
    }
    func commit(_ next: PasswordVaultPayload) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        try backend.writeVault(encoder.encode(next), create: !exists)
        exists = true; payload = next; pendingCleanupCount = next.pendingCleanup.count
    }
    func password(account: String) throws -> String? {
        try load()
        if let value = payload?.passwords[account] { return value }
        if payload?.handledAccounts.contains(account) != true, try backend.legacyAccounts().contains(account) {
            throw PasswordVaultError.migrationRequired
        }
        return nil
    }
    func save(_ password: String, account: String) throws {
        try SSHPasswordPolicy.validate(password); try load()
        var next = payload!
        next.passwords[account] = password; next.handledAccounts.insert(account)
        if try backend.legacyAccounts().contains(account) { next.pendingCleanup.insert(account) }
        try commit(next)
    }
    func remove(account: String) throws {
        try load()
        var next = payload!
        next.passwords.removeValue(forKey: account); next.handledAccounts.insert(account)
        if try backend.legacyAccounts().contains(account) { next.pendingCleanup.insert(account) }
        try commit(next)
        try cleanup(account: account)
    }
    func insertPasswords(_ passwords: [String: String]) throws -> PasswordVaultInsertion {
        try load()
        let legacy = try backend.legacyAccounts()
        for (account, password) in passwords {
            guard !account.isEmpty, payload!.passwords[account] == nil,
                  !payload!.handledAccounts.contains(account), !legacy.contains(account) else {
                throw PasswordVaultError.insertionConflict
            }
            try SSHPasswordPolicy.validate(password)
        }
        var next = payload!
        next.passwords.merge(passwords) { _, new in new }
        next.handledAccounts.formUnion(passwords.keys)
        if !passwords.isEmpty { try commit(next) }
        return PasswordVaultInsertion(passwords: passwords)
    }
    func rollbackInsertion(_ insertion: PasswordVaultInsertion) throws {
        try load()
        guard insertion.passwords.allSatisfy({ payload!.passwords[$0.key] == $0.value }) else {
            throw PasswordVaultError.verificationFailed
        }
        var next = payload!
        for account in insertion.passwords.keys {
            next.passwords.removeValue(forKey: account)
            next.handledAccounts.remove(account); next.pendingCleanup.remove(account)
        }
        if !insertion.passwords.isEmpty { try commit(next) }
    }
    /// Read-back must precede deletion, including retries after a previous process crashed.
    func cleanup(account: String) throws {
        guard payload!.pendingCleanup.contains(account) else { return }
        do {
            guard let data = try backend.readVault(), try decode(data) == payload else {
                throw PasswordVaultError.verificationFailed
            }
        } catch {
            // A failed verification invalidates memory too; never overwrite an unreadable vault on retry.
            payload = nil
            throw error
        }
        try backend.deleteLegacy(account: account)
        var next = payload!; next.pendingCleanup.remove(account)
        try commit(next)
    }
    func migrateOne(account: String) throws -> Bool {
        try load()
        var next = payload!
        if next.passwords[account] != nil || next.handledAccounts.contains(account) {
            if try backend.legacyAccounts().contains(account) { next.pendingCleanup.insert(account) }
        } else if let value = try backend.readLegacy(account: account) {
            next.passwords[account] = value; next.handledAccounts.insert(account); next.pendingCleanup.insert(account)
        } else {
            next.handledAccounts.insert(account)
            try commit(next)
            return false
        }
        if next != payload { try commit(next) }
        try cleanup(account: account)
        return true
    }
}

@MainActor
final class KeychainPasswords: PasswordVault {
    static let shared = KeychainPasswords()
    private let worker: PasswordVaultWorker
    private var loading: Task<Void, Error>?
    private let migrationLock = PasswordOperationLock()
    init(backend: any PasswordKeychainBackend = SystemPasswordKeychain()) { worker = PasswordVaultWorker(backend: backend) }
    private func perform<T: Sendable>(_ operation: @escaping @Sendable (PasswordVaultWorker) throws -> T) async throws -> T {
        let worker = worker
        return try await withCheckedThrowingContinuation { continuation in
            worker.queue.async { continuation.resume(with: Result { try operation(worker) }) }
        }
    }
    private func unlock() async throws {
        if let loading { try await loading.value; return }
        let task = Task { try await perform { try $0.load() } }
        loading = task
        defer { loading = nil }
        try await task.value
    }
    func password(account: String) async throws -> String? {
        try await unlock(); try Task.checkCancellation()
        return try await perform { try $0.password(account: account) }
    }
    func save(_ password: String, account: String) async throws {
        try await unlock(); try Task.checkCancellation()
        try await perform { try $0.save(password, account: account) }
    }
    func remove(account: String) async throws {
        try await unlock(); try Task.checkCancellation()
        try await perform { try $0.remove(account: account) }
    }
    func insertPasswords(_ passwords: [String: String]) async throws -> PasswordVaultInsertion {
        try await unlock(); try Task.checkCancellation()
        return try await perform { try $0.insertPasswords(passwords) }
    }
    func rollbackInsertion(_ insertion: PasswordVaultInsertion) async throws {
        // Compensation must run even when the importing task has been cancelled.
        try await unlock()
        try await perform { try $0.rollbackInsertion(insertion) }
    }
    func legacyAccounts() async throws -> Set<String> { try await perform { try $0.backend.legacyAccounts() } }
    func migrate(accounts: [String], progress: @escaping @MainActor (PasswordMigrationProgress) -> Void) async throws {
        await migrationLock.acquire(); defer { migrationLock.release() }
        try Task.checkCancellation(); try await unlock()
        // Pending cleanup can outlive a deleted/retargeted catalog entry.
        let cleanup = try await perform { $0.payload!.pendingCleanup }
        var seen: Set<String> = []
        let work = (accounts + cleanup.sorted()).filter { seen.insert($0).inserted }
        var state = PasswordMigrationProgress(total: work.count, pendingCleanup: cleanup.count)
        progress(state)
        for account in work {
            try Task.checkCancellation()
            do {
                let found = try await perform { try $0.migrateOne(account: account) }
                state.processed += 1; if !found { state.missing += 1 }
                state.pendingCleanup = try await perform { $0.pendingCleanupCount }
                progress(state)
            } catch {
                state.pendingCleanup = (try? await perform { $0.pendingCleanupCount }) ?? state.pendingCleanup
                progress(state); throw error
            }
        }
    }
}
