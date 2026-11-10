import Foundation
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
