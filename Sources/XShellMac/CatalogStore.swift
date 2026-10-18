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
    private func retainConnectionFolders(_ catalog: inout Catalog) {
        var folders = Set(catalog.connectionFolders)
        for connection in catalog.connections {
            // Preserve legacy labels as-is; only materialize valid directory paths.
            if (try? ConnectionFolder.validate(connection.group)) != nil {
                folders.formUnion(ConnectionFolder.ancestors(of: connection.group))
            }
        }
        catalog.connectionFolders = folders.sorted()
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
        value = next
        NotificationCenter.default.post(name: Self.changed, object: self)
        onChange?()
    }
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
    func modify(_ body: (inout Catalog) -> Void) -> Bool {
        guard canWrite() else { return false }
        guard !isSavingCredentials else {
            reportError(L10n.text("password_vault.busy"), L10n.text("password_vault.wait_for_save")); return false
        }
        var next = value; body(&next); retainConnectionFolders(&next)
        // Metadata-only callers stay synchronous. Credential deletions must use the async transaction.
        guard obsoletePasswords(in: next).isEmpty else {
            reportError(L10n.text("password_vault.busy"), L10n.text("password_vault.async_required")); return false
        }
        do { try file.save(next); notifySaved(next); return true }
        catch { reportError(L10n.text("catalog_store.save_failed_original_configuration_unchanged"), error.localizedDescription); return false }
    }
    @discardableResult
    func modifyConnections(_ body: (inout Catalog) throws -> Void) async -> Bool {
        await credentialOperations.acquire()
        defer { isSavingCredentials = false; credentialOperations.release() }
        guard canWrite(), !Task.isCancelled else { return false }
        isSavingCredentials = true
        do {
            var next = value; try body(&next); retainConnectionFolders(&next)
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
    @discardableResult
    func upsert(_ edit: ConnectionEdit) async -> Bool {
        guard canWrite() else { return false }
        if edit.profile.authenticationMethod == .password, let preparePasswordAccess,
           !(await preparePasswordAccess(edit.profile.credentialAccount)) { return false }
        await credentialOperations.acquire()
        defer { isSavingCredentials = false; credentialOperations.release() }
        guard canWrite(), !Task.isCancelled else { return false }
        isSavingCredentials = true
        let profile = edit.profile
        var next = value
        if let i = next.connections.firstIndex(where: { $0.id == profile.id }) { next.connections[i] = profile }
        else { next.connections.append(profile) }
        retainConnectionFolders(&next)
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

@MainActor
func editCommand(_ existing: QuickCommand? = nil) -> QuickCommand? {
    let current = existing ?? QuickCommand()
    let name = NSTextField(string: current.name), group = NSTextField(string: current.group)
    let mode = NSPopUpButton(frame: .zero, pullsDown: false)
    mode.addItems(withTitles: CommandMode.allCases.map(\.title)); mode.selectItem(at: CommandMode.allCases.firstIndex(of: current.mode) ?? 0)
    let danger = NSButton(checkboxWithTitle: L10n.text("catalog_store.dangerous_command_confirm_before_each_send"), target: nil, action: nil)
    danger.state = current.dangerous ? .on : .off
    let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 150))
    text.isRichText = false; text.isAutomaticQuoteSubstitutionEnabled = false
    text.isAutomaticDashSubstitutionEnabled = false; text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    text.string = current.text
    let scroll = NSScrollView(frame: text.frame); scroll.hasVerticalScroller = true; scroll.documentView = text; scroll.borderType = .bezelBorder
    let grid = NSGridView(views: [[label(L10n.text("common.name")), name], [label(L10n.text("common.group")), group], [label(L10n.text("common.send_mode")), mode], [label(L10n.text("catalog_store.confirmation")), danger]])
    grid.columnSpacing = 10; grid.rowSpacing = 8
    let stack = NSStackView(views: [grid, scroll]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
    stack.frame = NSRect(x: 0, y: 0, width: 540, height: 290)
    scroll.widthAnchor.constraint(equalToConstant: 540).isActive = true; scroll.heightAnchor.constraint(equalToConstant: 150).isActive = true
    name.widthAnchor.constraint(greaterThanOrEqualToConstant: 380).isActive = true
    let alert = NSAlert(); alert.messageText = existing == nil ? L10n.text("catalog_store.new_quick_command") : L10n.text("catalog_store.edit_quick_command")
    alert.informativeText = L10n.text("catalog_store.commands_are_saved_locally_do_not_include_passwords_private")
    alert.accessoryView = stack; alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
    while alert.runModal() == .alertFirstButtonReturn {
        let value = QuickCommand(id: current.id, name: name.stringValue, group: group.stringValue, text: text.string,
                                 mode: CommandMode.allCases[max(0, mode.indexOfSelectedItem)], dangerous: danger.state == .on)
        do { try value.validate(); return value } catch { message(L10n.text("catalog_store.invalid_command_configuration"), error.localizedDescription) }
    }
    return nil
}
