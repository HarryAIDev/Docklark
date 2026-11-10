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

enum PasswordVaultError: Error, LocalizedError {
    case verificationFailed, batchUnavailable, insertionConflict
    var errorDescription: String? {
        switch self {
        case .verificationFailed: L10n.text("password_vault.verification_failed")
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

}

extension PasswordVault {
    // Preview/test vaults without a batch implementation must fail before writing anything.
    func insertPasswords(_ passwords: [String: String]) async throws -> PasswordVaultInsertion { throw PasswordVaultError.batchUnavailable }
    func rollbackInsertion(_ insertion: PasswordVaultInsertion) async throws { throw PasswordVaultError.batchUnavailable }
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
