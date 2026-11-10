import AppKit
import SessionCore

@MainActor
final class SSHKeyManagerController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let library: SSHKeyLibrary
    private let referencedPaths: [String]
    var referenceProvider: (() -> [String])?
    // Tests replace dialogs while exercising the real filesystem and UI actions.
    var confirmDeletion: ((SSHKeyRecord) -> Bool)?
    var messagePresenter: ((String, String) -> Void)?
    private let table = NSTableView()
    private let status = label(L10n.text("ssh_key_manager_controller.keys_are_stored_locally_passphrases_are_never_saved_in"), small: true)
    private let progress = NSProgressIndicator()
    private var records: [SSHKeyRecord] = []
    private var fingerprintDisplays: [UUID: String] = [:]
    private var buttons: [NSButton] = []
    private var selectionButtons: [NSButton] = []
    private var useButton: NSButton?
    private var busy = false
    private var modal = false
    private var selectedPath: String?
    init(library: SSHKeyLibrary = .standard, referencedPaths: [String] = []) {
        self.library = library; self.referencedPaths = referencedPaths
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 840, height: 500),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.text("ssh_key_manager_controller.user_key_manager"); window.isReleasedWhenClosed = false; window.delegate = self
        window.minSize = NSSize(width: 820, height: 420)
        for (id, title, width) in [("name", L10n.text("common.name"), 180.0), ("type", L10n.text("ssh_key_manager_controller.contents"), 100.0), ("fingerprint", L10n.text("ssh_key_manager_controller.algorithm_size_sha256_fingerprint"), 500.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width
            table.addTableColumn(column)
        }
        table.dataSource = self; table.delegate = self; table.rowHeight = 28; table.usesAlternatingRowBackgroundColors = true
        table.target = self; table.doubleAction = #selector(showProperties)
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.documentView = table
        let actions: [(String, () -> Void)] = [
            (L10n.text("ssh_key_manager_controller.generate"), { [weak self] in self?.usingVault { self?.generate() } }),
            (L10n.text("ssh_key_manager_controller.import_private_key"), { [weak self] in self?.usingVault { self?.importKey(privateKey: true) } }),
            (L10n.text("ssh_key_manager_controller.import_public_key"), { [weak self] in self?.importKey(privateKey: false) }),
            (L10n.text("ssh_key_manager_controller.properties_public_key"), { [weak self] in self?.showProperties() }),
            (L10n.text("ssh_key_manager_controller.copy_public_key"), { [weak self] in self?.copyPublicKey() }),
            (L10n.text("common.export"), { [weak self] in self?.usingVault { self?.exportKey() } }),
            (L10n.text("common.delete_2"), { [weak self] in self?.usingVault { self?.remove() } })
        ]
        buttons = actions.map { ActionButton($0.0, action: $0.1) }
        selectionButtons = Array(buttons.dropFirst(3))
        let toolbar = NSStackView(views: buttons); toolbar.spacing = 6
        let use = ActionButton(L10n.text("ssh_key_manager_controller.use_selected_private_key")) { [weak self] in self?.usingVault { self?.choose() } }
        useButton = use
        let close = ActionButton(L10n.text("common.close")) { [weak self] in self?.finish() }
        buttons += [use, close]
        progress.style = .spinning; progress.controlSize = .small; progress.isDisplayedWhenStopped = false
        let footer = NSStackView(views: [progress, status, use, close]); footer.spacing = 10
        let root = NSView(); window.contentView = root
        for view in [toolbar, scroll, footer] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 12), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12), footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)
        ])
        refresh(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func usingVault(_ action: @escaping @MainActor () -> Void) {
        guard library.usesEncryptedStorage, library.directory.standardizedFileURL == DocklarkDataPaths.standard.keys.standardizedFileURL else { action(); return }
        Task { @MainActor in
            do {
                guard !LocalVaultController.shared.isSavingCredentials else { throw LocalVaultError.conflict }
                try await LocalVaultController.shared.ensureUnlocked()
                guard !LocalVaultController.shared.isSavingCredentials else { throw LocalVaultError.conflict }
                action()
            }
            catch is CancellationError {}
            catch { showFailure(toolText("凭据库未解锁", "Vault is locked"), error.localizedDescription) }
        }
    }
    func runSelection() -> String? {
        guard let window else { return nil }
        modal = true; selectedPath = nil; window.makeKeyAndOrderFront(nil)
        _ = NSApp.runModal(for: window); modal = false; window.orderOut(nil)
        return selectedPath
    }
    private var selected: SSHKeyRecord? { records.indices.contains(table.selectedRow) ? records[table.selectedRow] : nil }
    func refresh() {
        guard !busy else { return }
        if let error = reload(select: selected?.id) {
            showFailure(L10n.text("ssh_key_manager_controller.unable_to_read_key_library"), error.localizedDescription)
        } else {
            status.stringValue = L10n.text("ssh_key_manager_controller.keys_are_stored_locally_passphrases_are_never_saved_in")
        }
    }
    private func reload(select id: UUID? = nil) -> Error? {
        defer { updateButtons() }
        do {
            let next = try library.records()
            let displays = Dictionary(uniqueKeysWithValues: next.map { record in
                (record.id, record.displayFingerprint(publicKey: try? library.publicKey(record)))
            })
            records = next; fingerprintDisplays = displays; table.reloadData()
            let selection = id.flatMap { id in records.firstIndex(where: { $0.id == id }) }
            table.selectRowIndexes(selection.map { IndexSet(integer: $0) } ?? IndexSet(), byExtendingSelection: false)
            return nil
        } catch { return error }
    }
    private func showFailure(_ title: String, _ detail: String, statusText: String? = nil) {
        status.stringValue = statusText ?? title
        if let messagePresenter { messagePresenter(title, detail) } else { message(title, detail) }
    }
    func finishKeyOperation(_ outcome: Result<SSHKeyRecord, Error>) {
        switch outcome {
        case .success(let record):
            if let error = reload(select: record.id) {
                showFailure(L10n.text("ssh_key_manager_controller.operation_completed_refresh_failed"), error.localizedDescription)
            } else {
                status.stringValue = L10n.text("ssh_key_manager_controller.completed", record.name)
            }
        case .failure(let error):
            showFailure(L10n.text("ssh_key_manager_controller.key_operation_failed"), error.localizedDescription,
                        statusText: L10n.text("ssh_key_manager_controller.operation_incomplete"))
        }
        busy = false; updateButtons(); progress.stopAnimation(nil)
    }
    private func updateButtons() {
        buttons.forEach { $0.isEnabled = !busy }
        selectionButtons.forEach { $0.isEnabled = !busy && selected != nil }
        useButton?.isEnabled = !busy && selected?.hasPrivateKey == true
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }
    func numberOfRows(in tableView: NSTableView) -> Int { records.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard records.indices.contains(row) else { return nil }; let key = records[row]
        let text: String
        switch tableColumn?.identifier.rawValue {
        case "type": text = key.hasPrivateKey ? L10n.text("ssh_key_manager_controller.public_private_key") : L10n.text("ssh_key_manager_controller.public_key_only")
        case "fingerprint": text = fingerprintDisplays[key.id] ?? key.displayFingerprint()
        default: text = key.name
        }
        let field = label(text); field.toolTip = text; return field
    }
    private func perform(_ title: String, operation: @escaping @Sendable () throws -> SSHKeyRecord) {
        guard !busy else { return }
        busy = true; updateButtons(); progress.startAnimation(nil); status.stringValue = title
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let outcome = Result { try operation() }
            // Also deliver while the key picker is inside NSApp.runModal(for:).
            RunLoop.main.perform(inModes: [.default, .modalPanel, .eventTracking]) { [self] in
                MainActor.assumeIsolated {
                    finishKeyOperation(outcome)
                }
            }
        }
    }
    private func generate() {
        guard !busy else { return }
        let name = NSTextField(string: "id_ed25519"), comment = NSTextField(string: "Docklark")
        let algorithm = NSPopUpButton(frame: .zero, pullsDown: false)
        algorithm.addItems(withTitles: SSHKeyLibrary.Algorithm.allCases.map(\.title))
        let secret = NSSecureTextField(), confirmation = NSSecureTextField()
        let form = NSGridView(views: [[label(L10n.text("common.name")), name], [label(L10n.text("ssh_key_manager_controller.algorithm")), algorithm], [label(L10n.text("ssh_key_manager_controller.comment")), comment], [label(L10n.text("ssh_key_manager_controller.passphrase")), secret], [label(L10n.text("ssh_key_manager_controller.confirm_passphrase")), confirmation]])
        form.rowSpacing = 10; form.columnSpacing = 12; form.frame.size = NSSize(width: 500, height: 180)
        name.widthAnchor.constraint(equalToConstant: 380).isActive = true
        let alert = NSAlert(); alert.messageText = L10n.text("ssh_key_manager_controller.generate_ssh_key_pair")
        alert.informativeText = L10n.text("ssh_key_manager_controller.uses_system_ssh_keygen_the_passphrase_encrypts_the_private")
        alert.accessoryView = form; alert.addButton(withTitle: L10n.text("ssh_key_manager_controller.generate_2")); alert.addButton(withTitle: L10n.text("common.cancel"))
        defer { secret.stringValue = ""; confirmation.stringValue = "" }
        while alert.runModal() == .alertFirstButtonReturn {
            guard secret.stringValue == confirmation.stringValue else { message(L10n.text("ssh_key_manager_controller.passphrases_do_not_match")); continue }
            if !library.usesEncryptedStorage, secret.stringValue.isEmpty, !confirm(L10n.text("ssh_key_manager_controller.generate_an_unencrypted_private_key"), L10n.text("ssh_key_manager_controller.anyone_who_can_read_this_file_may_be_able"), accept: L10n.text("ssh_key_manager_controller.generate_anyway")) { continue }
            let value = name.stringValue, note = comment.stringValue, passphrase = secret.stringValue
            let choice = SSHKeyLibrary.Algorithm.allCases[max(0, algorithm.indexOfSelectedItem)], library = self.library
            perform(L10n.text("ssh_key_manager_controller.generating_key")) { try library.generate(name: value, algorithm: choice, comment: note, passphrase: passphrase) }
            return
        }
    }
    private func importKey(privateKey: Bool) {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = privateKey ? L10n.text("ssh_key_manager_controller.import_a_copy_of_an_openssh_pem_private_key") : L10n.text("ssh_key_manager_controller.import_a_single_line_openssh_public_key_a_public")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let name = NSTextField(string: url.lastPathComponent), secret = NSSecureTextField()
        let form = NSGridView(views: privateKey ? [[label(L10n.text("common.name")), name], [label(L10n.text("ssh_key_manager_controller.decryption_passphrase")), secret]] : [[label(L10n.text("common.name")), name]])
        form.columnSpacing = 12; form.rowSpacing = 10; form.frame.size = NSSize(width: 480, height: privateKey ? 80 : 40)
        name.widthAnchor.constraint(equalToConstant: 360).isActive = true
        let alert = NSAlert(); alert.messageText = privateKey ? L10n.text("ssh_key_manager_controller.import_private_key_2") : L10n.text("ssh_key_manager_controller.import_public_key_2")
        alert.informativeText = library.usesEncryptedStorage ? toolText("私钥及其口令将保存到本地加密库，原文件保留。", "The private key and passphrase are saved in the encrypted vault. The source file is preserved.") : L10n.text("ssh_key_manager_controller.the_passphrase_is_used_only_to_validate_the_private")
        alert.accessoryView = form; alert.addButton(withTitle: L10n.text("common.import")); alert.addButton(withTitle: L10n.text("common.cancel"))
        defer { secret.stringValue = "" }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = name.stringValue, passphrase = secret.stringValue, library = self.library
        perform(L10n.text("ssh_key_manager_controller.validating_and_importing_key")) { try library.importKey(from: url, name: value, privateKey: privateKey, passphrase: passphrase) }
    }
    @objc private func showProperties() {
        guard !busy, let selected else { return }
        do {
            let publicKey = try library.publicKey(selected)
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 660, height: 220))
            text.isEditable = false; text.isSelectable = true; text.isRichText = false
            text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.string = publicKey
            let scroll = NSScrollView(frame: text.frame); scroll.hasVerticalScroller = true; scroll.documentView = text
            let alert = NSAlert(); alert.messageText = selected.name
            alert.informativeText = L10n.text("ssh_key_manager_controller.n_nprovide_the_public_key_below_to_your_server", selected.displayFingerprint(publicKey: publicKey))
            alert.accessoryView = scroll; alert.addButton(withTitle: L10n.text("common.close")); alert.addButton(withTitle: L10n.text("ssh_key_manager_controller.copy_public_key"))
            if alert.runModal() == .alertSecondButtonReturn {
                copy(publicKey); status.stringValue = L10n.text("ssh_key_manager_controller.public_key_copied")
            }
        } catch { showFailure(L10n.text("ssh_key_manager_controller.unable_to_read_public_key"), error.localizedDescription) }
    }
    private func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
    private func copyPublicKey() {
        guard !busy, let selected else { return }
        do { copy(try library.publicKey(selected)); status.stringValue = L10n.text("ssh_key_manager_controller.public_key_copied") }
        catch { showFailure(L10n.text("ssh_key_manager_controller.copy_failed"), error.localizedDescription) }
    }
    private func exportKey() {
        guard !busy, let selected else { return }
        let alert = NSAlert(); alert.messageText = L10n.text("ssh_key_manager_controller.export", "\(selected.name)")
        alert.informativeText = L10n.text("ssh_key_manager_controller.public_keys_can_be_shared_with_your_server_administrator")
        alert.addButton(withTitle: L10n.text("ssh_key_manager_controller.export_public_key")); alert.addButton(withTitle: L10n.text("common.cancel"))
        if selected.hasPrivateKey { alert.addButton(withTitle: L10n.text("ssh_key_manager_controller.export_private_key")) }
        let choice = alert.runModal(); guard choice != .alertSecondButtonReturn else { return }
        let privateKey = choice == .alertThirdButtonReturn
        if privateKey, !confirm(L10n.text("ssh_key_manager_controller.export_a_copy_of_this_private_key"), L10n.text("ssh_key_manager_controller.the_private_key_will_not_be_copied_to_the"), accept: L10n.text("ssh_key_manager_controller.export_private_key_2")) { return }
        if privateKey, library.usesEncryptedStorage {
            do {
                if let passphrase = try library.storedPassphrase(selected), !passphrase.isEmpty {
                    let notice = NSAlert(); notice.messageText = toolText("导出的私钥保留独立口令", "The exported key keeps its own passphrase")
                    notice.informativeText = toolText("此口令与 Docklark 主密码不同；自动生成的私钥也有独立口令。使用导出的私钥需要它。点击按钮可复制口令，请妥善保管。", "This is separate from the Docklark master password. Automatically generated keys also have a passphrase. You will need it to use the exported key. Copy and store it securely.")
                    let copy = ActionButton(toolText("复制私钥口令", "Copy key passphrase")) { [weak self] in self?.copy(passphrase) }
                    copy.frame.size = NSSize(width: 220, height: 30); notice.accessoryView = copy
                    notice.addButton(withTitle: toolText("继续导出", "Continue export")); notice.addButton(withTitle: L10n.text("common.cancel"))
                    guard notice.runModal() == .alertFirstButtonReturn else { return }
                }
            } catch { showFailure(L10n.text("common.export_failed"), error.localizedDescription); return }
        }
        let panel = NSSavePanel(); panel.message = L10n.text("ssh_key_manager_controller.to_protect_existing_files_exports_never_overwrite_them_choose"); panel.nameFieldStringValue = "Docklark-key-\(selected.id.uuidString.prefix(8))" + (privateKey ? "" : ".pub")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Do not permit an export to overwrite any managed key or its metadata.
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        let root = library.directory.standardizedFileURL.resolvingSymlinksInPath().path
        guard !target.hasPrefix(root + "/"), target != root else {
            showFailure(L10n.text("ssh_key_manager_controller.choose_a_location_outside_the_key_library"), ""); return
        }
        do {
            let data = try privateKey ? library.privateKeyData(selected) : Data(library.publicKey(selected).utf8)
            try SSHKeyLibrary.exportData(data, to: url)
            status.stringValue = L10n.text("ssh_key_manager_controller.exported", "\(privateKey ? L10n.text("common.private_key") : L10n.text("ssh_key_manager_controller.public_key"))")
        } catch { showFailure(L10n.text("common.export_failed"), error.localizedDescription) }
    }
    private func remove() {
        guard !busy, let selected else { return }
        let approved = confirmDeletion?(selected) ?? confirm(L10n.text("ssh_key_manager_controller.delete_key", selected.name),
            L10n.text("ssh_key_manager_controller.only_the_local_copy_managed_by_docklark_will_be"), accept: L10n.text("common.delete"))
        guard approved else { return }
        do {
            try library.remove(selected, referencedPaths: referenceProvider?() ?? referencedPaths)
            if let error = reload() {
                showFailure(L10n.text("ssh_key_manager_controller.deleted_refresh_failed"), error.localizedDescription)
            } else {
                status.stringValue = L10n.text("ssh_key_manager_controller.deleted", selected.name)
            }
        } catch { showFailure(L10n.text("ssh_key_manager_controller.key_not_deleted"), error.localizedDescription) }
    }
    private func choose() {
        guard !busy, let selected, selected.hasPrivateKey else { message(L10n.text("ssh_key_manager_controller.select_an_entry_with_a_private_key")); return }
        do { _ = try library.privateKeyData(selected) }
        catch { message(L10n.text("ssh_key_manager_controller.unable_to_use_private_key"), error.localizedDescription); return }
        if modal { selectedPath = library.privateKeyURL(selected).path; finish() }
        else { message(L10n.text("ssh_key_manager_controller.use_private_key"), L10n.text("ssh_key_manager_controller.select_private_key_authentication_in_connection_properties_then_choose")) }
    }
    private func finish() {
        guard !busy else { return }
        if modal { NSApp.stopModal(); window?.orderOut(nil) } else { window?.close() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !busy else { NSSound.beep(); return false }
        if modal { finish(); return false }; return true
    }
}
