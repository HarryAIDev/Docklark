import AppKit
import SessionCore

@MainActor
final class CatalogStore {
    static let changed = Notification.Name("Docklark.CatalogChanged")
    let file: CatalogFile
    let passwords: any PasswordVault
    private let credentialOperations = PasswordOperationLock()
    private(set) var isSavingCredentials = false
    var preparePasswordAccess: ((String) async -> Bool)?
    private(set) var value = Catalog()
    private(set) var loadError: String?
    private(set) var lockedByAnotherInstance = false
    private var fileLock: CatalogLock?
    var onChange: (() -> Void)?
    // Injectable reporting/credential storage keeps unit tests out of the real login keychain.
    var reportError: (String, String) -> Void = { message($0, $1) }
    init(url: URL? = nil, passwords: any PasswordVault = KeychainPasswords.shared) {
        self.passwords = passwords
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        // Keep the existing directory so upgrading does not discard saved connections.
        file = CatalogFile(url: url ?? support.appendingPathComponent("XShellMac/catalog.json"))
        do {
            fileLock = try CatalogLock(url: file.url.deletingLastPathComponent().appendingPathComponent("catalog.lock"))
            value = try file.load()
        } catch {
            lockedByAnotherInstance = (error as? CatalogLockError) == .alreadyInUse
            loadError = error.localizedDescription
        }
    }
    private func canWrite() -> Bool {
        guard loadError == nil else {
            reportError(L10n.text("catalog_store.configuration_is_read_only"), L10n.text("catalog_store.nback_up_and_repair_this_file_first", "\(loadError ?? "")", "\(file.url.path)")); return false
        }
        return true
    }
    private func retainGroups(_ catalog: inout Catalog) {
        var folders = Set(catalog.connectionFolders)
        for connection in catalog.connections {
            // Preserve legacy labels as-is; only materialize valid directory paths.
            if (try? ConnectionFolder.validate(connection.group)) != nil {
                folders.formUnion(ConnectionFolder.ancestors(of: connection.group))
            }
        }
        catalog.connectionFolders = folders.sorted()
        catalog.retainCommandGroups()
        catalog.retainFavoriteOrder()
    }
    var passwordAccounts: [String] {
        value.connections.filter { $0.authenticationMethod == .password }.map(\.credentialAccount)
    }
    private func obsoletePasswords(in next: Catalog) -> Set<String> {
        let retained = Set(next.connections.filter { $0.authenticationMethod == .password }.map(\.credentialAccount))
        return Set(passwordAccounts).subtracting(retained)
    }
    func requiresPasswordCleanup(_ next: Catalog) -> Bool { !obsoletePasswords(in: next).isEmpty }
    private func notifySaved(_ next: Catalog) {
        let removed = Set(value.commands.compactMap(\.secretReference)).subtracting(next.commands.compactMap(\.secretReference))
        value = next
        NotificationCenter.default.post(name: Self.changed, object: self)
        onChange?()
        for id in removed {
            Task { [weak self] in
                guard let self else { return }
                try? await performPasswordMaintenance {
                    guard !value.commands.contains(where: { $0.secretReference == id }) else { return }
                    try await passwords.remove(account: SensitiveSnippet.account(id))
                }
            }
        }
    }
    func publishSensitiveSnippet(_ next: Catalog) { notifySaved(next) }
    private func didSave(_ next: Catalog) async {
        let obsolete = obsoletePasswords(in: next)
        value = next
        // Delete only credentials whose connection was removed, changed endpoint, or left password mode.
        for account in obsolete {
            do { try await passwords.remove(account: account) }
            catch { reportError(L10n.text("catalog_store.connection_saved_old_password_cleanup_failed"), error.localizedDescription) }
        }
        notifySaved(next)
    }
    @discardableResult
    func modify(_ body: (inout Catalog) throws -> Void) -> Bool {
        guard canWrite() else { return false }
        guard !isSavingCredentials else {
            reportError(L10n.text("password_vault.busy"), L10n.text("password_vault.wait_for_save")); return false
        }
        do {
            var next = value; next.retainCommandGroups(); next.retainFavoriteOrder()
            try body(&next); retainGroups(&next)
            // Metadata-only callers stay synchronous. Credential deletions must use the async transaction.
            guard obsoletePasswords(in: next).isEmpty else {
                reportError(L10n.text("password_vault.busy"), L10n.text("password_vault.async_required")); return false
            }
            try file.save(next); notifySaved(next); return true
        }
        catch { reportError(L10n.text("catalog_store.save_failed_original_configuration_unchanged"), error.localizedDescription); return false }
    }
    @discardableResult
    func modifyConnections(ifCurrent: () -> Bool = { true }, _ body: (inout Catalog) throws -> Void) async -> Bool {
        await credentialOperations.acquire()
        defer { isSavingCredentials = false; credentialOperations.release() }
        guard ifCurrent(), canWrite(), !Task.isCancelled else { return false }
        isSavingCredentials = true
        do {
            var next = value; next.retainFavoriteOrder(); try body(&next); retainGroups(&next)
            try file.save(next); await didSave(next); return true
        } catch {
            reportError(L10n.text("catalog_store.save_failed_original_configuration_unchanged"), error.localizedDescription); return false
        }
    }
    func performPasswordMaintenance(_ body: () async throws -> Void) async throws {
        await credentialOperations.acquire()
        defer { isSavingCredentials = false; credentialOperations.release() }
        try Task.checkCancellation()
        guard loadError == nil else { throw ConfigurationError(L10n.text("catalog_store.configuration_is_read_only")) }
        isSavingCredentials = true
        try await body()
    }
    func connectionExportSnapshot(ids: Set<UUID>?, includePasswords: Bool) async throws -> ConnectionExportSnapshot {
        if !includePasswords {
            return ConnectionExportSnapshot(contents: .init(archive: ConnectionArchive(catalog: value, ids: ids)), missingPasswordCount: 0)
        }
        // Migration uses this same gate. Offer it before locking, never from inside the snapshot.
        let candidates = value.connections.filter { (ids == nil || ids!.contains($0.id)) && $0.authenticationMethod == .password }
        for profile in candidates {
            try Task.checkCancellation()
            if let preparePasswordAccess, !(await preparePasswordAccess(profile.credentialAccount)) { throw CancellationError() }
        }
        await credentialOperations.acquire()
        defer { isSavingCredentials = false; credentialOperations.release() }
        try Task.checkCancellation()
        isSavingCredentials = true
        let catalog = value
        var contents = ConnectionBackupContents(archive: ConnectionArchive(catalog: catalog, ids: ids))
        var missing = 0
        for profile in catalog.connections where (ids == nil || ids!.contains(profile.id)) && profile.authenticationMethod == .password {
            try Task.checkCancellation()
            if let password = try await passwords.password(account: profile.credentialAccount) {
                contents.passwords.append(.init(connectionID: profile.id, value: password))
            } else { missing += 1 }
        }
        try Task.checkCancellation()
        try contents.validate()
        return ConnectionExportSnapshot(contents: contents, missingPasswordCount: missing)
    }

    @discardableResult
    func importConnections(_ contents: ConnectionBackupContents, ifCurrent: () -> Bool = { true }) async -> Bool {
        await credentialOperations.acquire()
        defer { isSavingCredentials = false; credentialOperations.release() }
        guard ifCurrent(), canWrite(), !Task.isCancelled else { return false }
        isSavingCredentials = true
        do {
            try contents.validate()
            let imported = try contents.archive.appendingWithIDMapping(to: value)
            var next = imported.catalog
            let restored = Dictionary(uniqueKeysWithValues: contents.passwords.map { (imported.connectionIDs[$0.connectionID]!, $0.value) })
            var credentials: [String: String] = [:]
            for index in next.connections.indices {
                if let password = restored[next.connections[index].id] {
                    next.connections[index].authentication = .password
                    credentials[next.connections[index].credentialAccount] = password
                }
            }
            retainGroups(&next)
            _ = try file.encoded(next) // Size/validation errors must precede all credential writes.
            let insertion = credentials.isEmpty ? nil : try await passwords.insertPasswords(credentials)
            do {
                guard ifCurrent(), !Task.isCancelled else { throw CancellationError() }
                try file.save(next)
            } catch {
                if let insertion {
                    do { try await passwords.rollbackInsertion(insertion) }
                    catch {
                        reportError(L10n.text("connection_backup.rollback_failed"), L10n.text("connection_backup.rollback_failed_detail"))
                        return false
                    }
                }
                throw error
            }
            notifySaved(next); return true
        } catch is CancellationError { return false }
        catch {
            reportError(L10n.text("catalog_manager_controller.import_failed_original_configuration_unchanged"), error.localizedDescription)
            return false
        }
    }
    @discardableResult
    func upsert(_ edit: ConnectionEdit, ifCurrent: () -> Bool = { true }) async -> Bool {
        guard ifCurrent(), canWrite() else { return false }
        if edit.profile.authenticationMethod == .password, let preparePasswordAccess,
           !(await preparePasswordAccess(edit.profile.credentialAccount)) { return false }
        await credentialOperations.acquire()
        defer { isSavingCredentials = false; credentialOperations.release() }
        // A UI request may outlive its connection/window while awaiting access or another save.
        guard ifCurrent(), canWrite(), !Task.isCancelled else { return false }
        isSavingCredentials = true
        let profile = edit.profile
        var next = value; next.retainFavoriteOrder()
        if let i = next.connections.firstIndex(where: { $0.id == profile.id }) { next.connections[i] = profile }
        else { next.connections.append(profile) }
        retainGroups(&next)
        do {
            try next.validate()
            var previousPassword: String?
            let changesPassword = profile.authenticationMethod == .password && edit.password != nil
            if profile.authenticationMethod == .password {
                previousPassword = try await passwords.password(account: profile.credentialAccount)
                if let password = edit.password {
                    try SSHPasswordPolicy.validate(password)
                    try await passwords.save(password, account: profile.credentialAccount)
                } else if previousPassword == nil {
                    throw ConfigurationError(L10n.text("catalog_store.this_connection_has_no_saved_password_edit_the_connection"))
                }
            }
            do { try file.save(next) }
            catch {
                if changesPassword {
                    do {
                        // Compensation must finish even if the caller cancelled while saving.
                        try await Task { @MainActor [passwords] in
                            if let previousPassword { try await passwords.save(previousPassword, account: profile.credentialAccount) }
                            else { try await passwords.remove(account: profile.credentialAccount) }
                        }.value
                    } catch {
                        reportError(L10n.text("catalog_store.configuration_save_and_password_rollback_failed"), L10n.text("catalog_store.the_original_connection_settings_were_not_updated_edit_the", "\(error.localizedDescription)"))
                        return false
                    }
                }
                throw error
            }
            await didSave(next); return true
        } catch { reportError(L10n.text("catalog_store.connection_not_saved"), error.localizedDescription); return false }
    }
    @discardableResult
    func upsert(_ profile: ConnectionProfile) -> Bool {
        modify { catalog in
            if let i = catalog.connections.firstIndex(where: { $0.id == profile.id }) { catalog.connections[i] = profile }
            else { catalog.connections.append(profile) }
        }
    }
    @discardableResult
    func upsert(_ command: QuickCommand) -> Bool {
        modify { catalog in
            if let i = catalog.commands.firstIndex(where: { $0.id == command.id }) { catalog.commands[i] = command }
            else { catalog.commands.append(command) }
        }
    }
}
