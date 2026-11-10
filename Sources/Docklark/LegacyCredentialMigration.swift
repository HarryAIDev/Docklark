import Foundation
import SessionCore
#if DOCKLARK_LEGACY_CREDENTIAL_MIGRATION || DEBUG
import Security
#endif

/// The only production Keychain reader. Never used by normal credential operations.
protocol LegacyCredentialSource: Sendable {
    func passwords() throws -> [String: String]
    func aiSecrets() throws -> [String: Data]
    func cleanup() throws
}

#if DOCKLARK_LEGACY_CREDENTIAL_MIGRATION || DEBUG
struct SystemLegacyCredentialSource: LegacyCredentialSource {
    func passwords() throws -> [String: String] {
        let backend = SystemPasswordKeychain()
        let payload: PasswordVaultPayload
        if let data = try backend.readVault() {
            payload = try PropertyListDecoder().decode(PasswordVaultPayload.self, from: data)
            guard payload.version == 1, payload.pendingCleanup.isSubset(of: payload.handledAccounts),
                  payload.passwords.allSatisfy({ (try? SSHPasswordPolicy.validate($0.value)) != nil }) else { throw PasswordVaultError.invalidFormat }
        } else { payload = PasswordVaultPayload() }
        var result = payload.passwords
        for account in try backend.legacyAccounts().sorted() where !payload.handledAccounts.contains(account) && result[account] == nil {
            guard let value = try backend.readLegacy(account: account) else { throw LocalVaultError.verification }
            result[account] = value
        }
        return result
    }
    func aiSecrets() throws -> [String: Data] {
        let backend = SystemAIKeychain()
        let payload = try backend.readVault().map(AISecretVaultPayload.decode) ?? AISecretVaultPayload()
        var result = payload.values
        for account in try backend.legacyAccounts().sorted() where !payload.handledAccounts.contains(account) {
            guard let value = try backend.readLegacy(account), result[account].map({ $0 == value }) != false else { throw AIError.secretVaultMigration }
            result[account] = value
        }
        var checked = AISecretVaultPayload(); checked.values = result; try checked.validate()
        return result
    }
    func cleanup() throws {
        // User explicitly requests cleanup after migration verification; never run during migration.
        for service in [SystemPasswordKeychain.service, SystemPasswordKeychain.legacyService, SystemAIKeychain.service, SystemAIKeychain.legacyService] {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
            let status = try SystemKeychainAccess.perform { SecItemDelete(query as CFDictionary) }
            guard status == errSecSuccess || status == errSecItemNotFound else { throw LocalVaultError.verification }
        }
    }
}

#endif

/// Checkpoints are inside the encrypted vault. A finished migration never touches its source again.
enum LocalVaultMigration {
    static func copySecrets(vault: LocalCredentialVault, source: any LegacyCredentialSource, historyExists: Bool) async throws {
        let before = try await vault.snapshot(requireComplete: false)
        guard !before.migrationComplete else { return }
        if !before.sshCopied {
            let passwords = try await Task.detached { try source.passwords() }.value
            try Task.checkCancellation()
            try await vault.update(requireComplete: false) { next in
                for (account, value) in passwords {
                    guard next.passwords[account].map({ $0 == value }) != false else { throw LocalVaultError.conflict }
                    next.passwords[account] = value
                }
                next.sshCopied = true
            }
        }
        if !(try await vault.snapshot(requireComplete: false)).aiCopied {
            let secrets = try await Task.detached { try source.aiSecrets() }.value
            guard !historyExists || secrets[AISecretPolicy.historyAccount] != nil else { throw LocalVaultError.verification }
            try Task.checkCancellation()
            try await vault.update(requireComplete: false) { next in
                for (account, value) in secrets {
                    guard next.ai[account].map({ $0 == value }) != false else { throw LocalVaultError.conflict }
                    next.ai[account] = value
                }
                next.aiCopied = true
            }
        }
    }
}

enum LegacyCredentialSources {
    #if DOCKLARK_LEGACY_CREDENTIAL_MIGRATION
    static let enabled = true
    static func production() -> any LegacyCredentialSource { SystemLegacyCredentialSource() }
    #else
    static let enabled = false
    static func production() -> any LegacyCredentialSource { UnavailableLegacySource() }
    #endif
    private struct UnavailableLegacySource: LegacyCredentialSource {
        func passwords() throws -> [String: String] { throw LocalVaultError.notMigrated }
        func aiSecrets() throws -> [String: Data] { throw LocalVaultError.notMigrated }
        func cleanup() throws { throw LocalVaultError.notMigrated }
    }
}

