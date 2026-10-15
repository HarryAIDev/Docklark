import AppKit
import SessionCore

/// Fixed-size category pages keep authentication controls stable across repeated opens.
@MainActor
final class ConnectionEditorController: NSWindowController, NSWindowDelegate, NSTabViewDelegate {
    // Keep legacy .interactive decoding in SessionCore, but never offer it for editing.
    static let authenticationMethods: [SSHAuthenticationMethod] = [.password, .privateKey]
    private let current: ConnectionProfile
    private let isNew: Bool
    private let requiresPassword: Bool
    private let colors: TerminalColorSettings
    private let keyReferences: [String]
    private var groupPaths: [String] = []
    let nameField = NSTextField()
    let hostField = NSTextField()
    let portField = NSTextField()
    let userField = NSTextField()
    let groupField = NSComboBox()
    let authenticationPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let terminalColorPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let tabColorPicker: TabColorPicker
    let passwordField = NSSecureTextField()
    let keyField = NSTextField()
    let categoryTabs = NSTabView()
    let categoryPicker = NSSegmentedControl()
    private let notes = NSTextView()
    private let timeout = NSTextField()
    private let aliveInterval = NSTextField()
    private let aliveCount = NSTextField()
    private let compression = NSButton(checkboxWithTitle: L10n.text("connection_editor_controller.enable_ssh_compression"), target: nil, action: nil)
    private let favorite = NSButton(checkboxWithTitle: L10n.text("connection_editor_controller.show_in_favorites_bar"), target: nil, action: nil)
    private let forwardEditor: SSHForwardListEditor
    private var pickButton: NSButton!
    private var clearButton: NSButton!
    private var keyManagerButton: NSButton!
    private(set) var formRows: [NSView] = []
    private(set) var result: ConnectionEdit?

    init(existing: ConnectionProfile? = nil, colors: TerminalColorSettings = .shared,
         defaultGroup: String = "默认", groups: [String] = [], keyReferences: [String] = [], requiresPassword: Bool = false) {
        current = existing ?? ConnectionProfile(group: defaultGroup, authentication: .password)
        self.colors = colors; self.keyReferences = keyReferences; self.requiresPassword = requiresPassword
        tabColorPicker = TabColorPicker(value: current.tabColorRGB)
        forwardEditor = SSHForwardListEditor(items: current.sshOptions?.forwards ?? [])
        isNew = existing == nil
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 850, height: 650),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = existing == nil ? L10n.text("connection_editor_controller.new_connection") : L10n.text("connection_editor_controller.connection_properties")
        panel.isReleasedWhenClosed = false; panel.delegate = self
        nameField.stringValue = current.name; hostField.stringValue = current.host
        portField.stringValue = String(current.port); userField.stringValue = current.username
        groupPaths = Array(Set(groups + [current.group])).sorted()
        groupField.addItems(withObjectValues: groupPaths.map(ConnectionFolder.displayPath))
        groupField.completes = true
        if let index = groupPaths.firstIndex(of: current.group) { groupField.selectItem(at: index) }
        keyField.stringValue = current.identityFile; keyField.isEditable = false; keyField.isSelectable = true
        keyField.placeholderString = L10n.text("connection_editor_controller.choose_a_private_key_file_or_create_import_one")
        passwordField.placeholderString = isNew || requiresPassword || current.authenticationMethod != .password ? L10n.text("connection_editor_controller.enter_ssh_login_password") : L10n.text("connection_editor_controller.leave_blank_to_keep_the_saved_password_for_this")
        favorite.state = current.favorite ? .on : .off
        authenticationPicker.addItems(withTitles: Self.authenticationMethods.map(\.title))
        let method = current.authenticationMethod == .interactive
            ? (current.identityFile.isEmpty ? SSHAuthenticationMethod.password : .privateKey)
            : current.authenticationMethod
        authenticationPicker.selectItem(at: Self.authenticationMethods.firstIndex(of: method) ?? 0)
        authenticationPicker.target = self; authenticationPicker.action = #selector(authenticationChanged)
        terminalColorPicker.addItem(withTitle: L10n.text("connection_editor_controller.use_global_setting"))
        for choice in colors.choices {
            terminalColorPicker.addItem(withTitle: choice.title); terminalColorPicker.lastItem?.representedObject = choice.id
        }
        if let selected = current.terminalPaletteID ?? current.terminalColorScheme.map(TerminalPalette.legacyID) {
            if let item = terminalColorPicker.itemArray.first(where: { $0.representedObject as? String == selected }) { terminalColorPicker.select(item) }
            else {
                terminalColorPicker.addItem(withTitle: L10n.text("connection_editor_controller.unavailable_scheme_using_default"))
                terminalColorPicker.lastItem?.representedObject = selected; terminalColorPicker.select(terminalColorPicker.lastItem)
            }
        }
        notes.string = current.notes ?? ""; notes.isRichText = false
        notes.frame = NSRect(x: 0, y: 0, width: 600, height: 240)
        notes.isVerticallyResizable = true; notes.isHorizontallyResizable = false
        notes.textContainer?.widthTracksTextView = true
        notes.isAutomaticQuoteSubstitutionEnabled = false; notes.isAutomaticDashSubstitutionEnabled = false
        timeout.stringValue = String(current.sshOptions?.connectTimeout ?? 15)
        aliveInterval.stringValue = String(current.sshOptions?.keepAliveInterval ?? 30)
        aliveCount.stringValue = String(current.sshOptions?.keepAliveCount ?? 3)
        compression.state = current.sshOptions?.compression == true ? .on : .off
        buildInterface(); authenticationChanged(); panel.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(existing:)") }
    var selectedGroupPath: String {
        let index = groupField.indexOfSelectedItem
        if groupPaths.indices.contains(index), groupField.stringValue == ConnectionFolder.displayPath(groupPaths[index]) {
            return groupPaths[index]
        }
        return groupField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func buildInterface() {
        guard let root = window?.contentView else { return }
        categoryTabs.tabViewType = .noTabsBezelBorder
        categoryPicker.segmentCount = 4; categoryPicker.trackingMode = .selectOne
        categoryPicker.segmentStyle = .rounded
        categoryPicker.target = self; categoryPicker.action = #selector(categoryChanged)
        categoryPicker.setAccessibilityLabel(L10n.text("connection_editor_controller.connection_settings_categories"))
        let basic = NSView(), advanced = NSView(), keyHelp = NSView()
        for (title, view) in [(L10n.text("connection_editor_controller.connection_authentication"), basic), (L10n.text("connection_editor_controller.ssh_keepalive"), advanced), (L10n.text("connection_editor_controller.ssh_port_forwarding"), forwardEditor as NSView), (L10n.text("connection_editor_controller.user_keys"), keyHelp)] {
            let item = NSTabViewItem(identifier: title); item.label = title; item.view = view; categoryTabs.addTabViewItem(item)
        }
        for (index, item) in categoryTabs.tabViewItems.enumerated() {
            categoryPicker.setLabel(item.label, forSegment: index)
            categoryPicker.setWidth(max(150, ceil((item.label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width) + 24), forSegment: index)
        }
        categoryPicker.selectedSegment = 0; categoryTabs.delegate = self
        buildBasic(basic); buildAdvanced(advanced)
        let help = NSTextField(wrappingLabelWithString: L10n.text("connection_editor_controller.key_manager_can_generate_ed25519_rsa_and_ecdsa_key"))
        let openKeys = ActionButton(L10n.text("connection_editor_controller.open_user_key_manager")) { [weak self] in self?.manageKeys() }
        for view in [help, openKeys] { view.translatesAutoresizingMaskIntoConstraints = false; keyHelp.addSubview(view) }
        NSLayoutConstraint.activate([
            help.leadingAnchor.constraint(equalTo: keyHelp.leadingAnchor, constant: 20), help.trailingAnchor.constraint(equalTo: keyHelp.trailingAnchor, constant: -20),
            help.topAnchor.constraint(equalTo: keyHelp.topAnchor, constant: 20),
            openKeys.topAnchor.constraint(equalTo: help.bottomAnchor, constant: 20), openKeys.leadingAnchor.constraint(equalTo: help.leadingAnchor)
        ])
        let cancel = ActionButton(L10n.text("common.cancel")) { [weak self] in self?.finish(.cancel) }; cancel.keyEquivalent = "\u{1b}"
        let connect = ActionButton(L10n.text("connection_editor_controller.save_connect")) { [weak self] in self?.save(connect: true) }
        let save = ActionButton(L10n.text("common.save")) { [weak self] in self?.save() }; save.keyEquivalent = "\r"
        for view in [categoryPicker, categoryTabs, cancel, connect, save] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            categoryPicker.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            categoryPicker.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            categoryPicker.heightAnchor.constraint(equalToConstant: 28),
            categoryTabs.topAnchor.constraint(equalTo: categoryPicker.bottomAnchor, constant: 8), categoryTabs.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            categoryTabs.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12), categoryTabs.bottomAnchor.constraint(equalTo: save.topAnchor, constant: -12),
            save.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20), save.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            save.widthAnchor.constraint(equalToConstant: 90), save.heightAnchor.constraint(equalToConstant: 32),
            connect.trailingAnchor.constraint(equalTo: save.leadingAnchor, constant: -10), connect.centerYAnchor.constraint(equalTo: save.centerYAnchor),
            connect.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 132 : 110), connect.heightAnchor.constraint(equalToConstant: 32),
            cancel.trailingAnchor.constraint(equalTo: connect.leadingAnchor, constant: -10), cancel.centerYAnchor.constraint(equalTo: save.centerYAnchor),
            cancel.widthAnchor.constraint(equalToConstant: 90), cancel.heightAnchor.constraint(equalToConstant: 32)
        ])
        window?.initialFirstResponder = nameField; window?.recalculateKeyViewLoop()
    }
    @objc func categoryChanged() {
        let index = categoryPicker.selectedSegment
        guard categoryTabs.tabViewItems.indices.contains(index) else { return }
        categoryTabs.selectTabViewItem(at: index)
    }
    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let item = tabViewItem else { return }
        categoryPicker.selectedSegment = tabView.indexOfTabViewItem(item)
        window?.recalculateKeyViewLoop()
    }
    private func buildBasic(_ root: NSView) {
        let intro = NSTextField(wrappingLabelWithString: L10n.text("connection_editor_controller.enter_the_ssh_address_of_the_server_or_bastion"))
        intro.font = .systemFont(ofSize: 12)
        let note = NSTextField(wrappingLabelWithString: L10n.text("connection_editor_controller.passwords_are_stored_in_macos_keychain_changing_the_host"))
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        pickButton = ActionButton(L10n.text("connection_editor_controller.choose_file")) { [weak self] in self?.chooseKey() }
        clearButton = ActionButton(L10n.text("connection_editor_controller.clear")) { [weak self] in self?.keyField.stringValue = "" }
        keyManagerButton = ActionButton(L10n.text("connection_editor_controller.key_manager")) { [weak self] in self?.manageKeys() }
        let keys = NSView()
        for view in [keyField, pickButton!, keyManagerButton!, clearButton!] { view.translatesAutoresizingMaskIntoConstraints = false; keys.addSubview(view) }
        NSLayoutConstraint.activate([
            keyField.leadingAnchor.constraint(equalTo: keys.leadingAnchor), keyField.centerYAnchor.constraint(equalTo: keys.centerYAnchor), keyField.heightAnchor.constraint(equalToConstant: 24),
            keyField.trailingAnchor.constraint(equalTo: pickButton.leadingAnchor, constant: -4),
            pickButton.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 90 : 72), pickButton.centerYAnchor.constraint(equalTo: keys.centerYAnchor),
            pickButton.trailingAnchor.constraint(equalTo: keyManagerButton.leadingAnchor, constant: -4),
            keyManagerButton.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 100 : 74), keyManagerButton.centerYAnchor.constraint(equalTo: keys.centerYAnchor),
            keyManagerButton.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -4),
            clearButton.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 60 : 48), clearButton.centerYAnchor.constraint(equalTo: keys.centerYAnchor), clearButton.trailingAnchor.constraint(equalTo: keys.trailingAnchor)
        ])
        let fields: [(String, NSView)] = [(L10n.text("common.name"), nameField), (L10n.text("common.host"), hostField), (L10n.text("common.port"), portField), (L10n.text("common.username"), userField),
            (L10n.text("common.folder"), groupField), (L10n.text("connection_editor_controller.authentication"), authenticationPicker), (L10n.text("common.password"), passwordField), (L10n.text("common.private_key"), keys),
            (L10n.text("common.terminal_color_scheme"), terminalColorPicker), (L10n.text("common.tab_color"), tabColorPicker), (L10n.text("common.favorites"), favorite)]
        intro.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(intro)
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: root.topAnchor, constant: 18), intro.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            intro.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20), intro.heightAnchor.constraint(equalToConstant: 36)
        ])
        var previous: NSView = intro
        for (title, field) in fields {
            let row = makeRow(title, field: field, root: root, previous: previous)
            formRows.append(row); previous = row
        }
        note.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(note)
        NSLayoutConstraint.activate([
            note.topAnchor.constraint(equalTo: previous.bottomAnchor, constant: 12), note.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: intro.trailingAnchor), note.heightAnchor.constraint(equalToConstant: 36)
        ])
    }
    private func makeRow(_ title: String, field: NSView, root: NSView, previous: NSView) -> NSView {
        let row = NSView(); row.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(row)
        let caption = label(title); caption.alignment = .right
        for child in [caption, field] { child.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(child) }
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20), row.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            row.topAnchor.constraint(equalTo: previous.bottomAnchor, constant: 8), row.heightAnchor.constraint(equalToConstant: 28),
            caption.leadingAnchor.constraint(equalTo: row.leadingAnchor), caption.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 156 : 104), caption.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: caption.trailingAnchor, constant: 12), field.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: row.centerYAnchor), field.heightAnchor.constraint(equalToConstant: 26)
        ])
        return row
    }
    private func buildAdvanced(_ root: NSView) {
        let intro = NSTextField(wrappingLabelWithString: L10n.text("connection_editor_controller.these_settings_are_passed_to_system_openssh_a_keepalive"))
        intro.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(intro)
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: root.topAnchor, constant: 20), intro.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            intro.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20), intro.heightAnchor.constraint(equalToConstant: 42)
        ])
        var previous: NSView = intro
        for (title, field) in [(L10n.text("connection_editor_controller.connection_timeout_s"), timeout as NSView), (L10n.text("connection_editor_controller.keepalive_interval_s"), aliveInterval), (L10n.text("connection_editor_controller.max_missed_keepalives"), aliveCount), (L10n.text("connection_editor_controller.compression"), compression)] {
            previous = makeRow(title, field: field, root: root, previous: previous)
        }
        let caption = label(L10n.text("connection_editor_controller.connection_notes_never_executed_do_not_include_passwords_or"))
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        notes.font = .systemFont(ofSize: 13); notes.autoresizingMask = [.width]
        scroll.documentView = notes
        for view in [caption, scroll] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            caption.topAnchor.constraint(equalTo: previous.bottomAnchor, constant: 20), caption.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 8), scroll.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: intro.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20)
        ])
    }
    @objc func authenticationChanged() {
        let method = selectedMethod
        passwordField.isEnabled = method == .password; keyField.isEnabled = method == .privateKey
        pickButton.isEnabled = method == .privateKey; clearButton.isEnabled = method == .privateKey
        keyManagerButton.isEnabled = method == .privateKey
    }
    private var selectedMethod: SSHAuthenticationMethod {
        let index = authenticationPicker.indexOfSelectedItem
        return Self.authenticationMethods.indices.contains(index) ? Self.authenticationMethods[index] : .password
    }
    private func chooseKey() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = L10n.text("connection_editor_controller.choose_an_existing_private_key_only_its_absolute_path")
        if panel.runModal() == .OK, let url = panel.url { keyField.stringValue = url.path }
    }
    private func manageKeys() {
        let manager = SSHKeyManagerController(referencedPaths: keyReferences + [current.identityFile, keyField.stringValue])
        if let path = manager.runSelection() {
            keyField.stringValue = path
            authenticationPicker.selectItem(at: Self.authenticationMethods.firstIndex(of: .privateKey) ?? 1)
            authenticationChanged(); categoryTabs.selectTabViewItem(at: 0)
        }
    }
    private func integer(_ field: NSTextField, label: String) throws -> Int {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.allSatisfy({ $0 >= "0" && $0 <= "9" }), let value = Int(text) else { throw ConfigurationError(L10n.text("connection_editor_controller.must_be_an_integer", "\(label)")) }
        return value
    }
    private func save(connect: Bool = false) {
        do {
            let method = selectedMethod
            guard tabColorPicker.isValid else { throw ConfigurationError(L10n.text("connection_editor_controller.enter_a_six_digit_hexadecimal_tab_color_such_as")) }
            let paletteID = terminalColorPicker.selectedItem?.representedObject as? String
            let legacy: SessionCore.TerminalColorScheme? = paletteID.map { id in
                if id == TerminalPalette.systemID { return .system }
                return colors.resolved(id: id, legacy: current.terminalColorScheme).isDark ? .dark : .light
            }
            var options = current.sshOptions ?? ConnectionOptions()
            options.connectTimeout = try integer(timeout, label: L10n.text("connection_editor_controller.connection_timeout"))
            options.keepAliveInterval = try integer(aliveInterval, label: L10n.text("connection_editor_controller.keepalive_interval"))
            options.keepAliveCount = try integer(aliveCount, label: L10n.text("connection_editor_controller.max_missed_keepalives_2"))
            options.compression = compression.state == .on; options.forwards = forwardEditor.items
            let config = try SSHLaunchConfiguration(host: hostField.stringValue, port: portField.stringValue, username: userField.stringValue,
                identityFile: method == .privateKey ? keyField.stringValue : "", authentication: method, options: options)
            var profile = current
            profile.name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.host = config.host; profile.port = config.port; profile.username = config.username
            profile.identityFile = config.identityFile ?? ""; profile.authentication = method
            profile.group = selectedGroupPath
            // Preserve unusual legacy group labels until the user actually edits the group.
            if profile.group != current.group || isNew { try ConnectionFolder.validate(profile.group) }
            profile.favorite = favorite.state == .on; profile.terminalColorScheme = legacy
            profile.terminalPaletteID = paletteID; profile.tabColorRGB = tabColorPicker.value
            profile.notes = notes.string; profile.modifiedAt = Date(); profile.sshOptions = options
            try profile.validate()
            var password: String?
            if method == .password {
                if !passwordField.stringValue.isEmpty { try SSHPasswordPolicy.validate(passwordField.stringValue); password = passwordField.stringValue }
                else if isNew || requiresPassword || current.authenticationMethod != .password || current.credentialAccount != profile.credentialAccount {
                    throw ConfigurationError(L10n.text("connection_editor_controller.enter_this_server_s_ssh_login_password_in_this"))
                }
            }
            result = ConnectionEdit(profile: profile, password: password, connectAfterSave: connect); finish(.OK)
        } catch { message(L10n.text("connection_editor_controller.check_connection_settings"), error.localizedDescription) }
    }
    private func finish(_ response: NSApplication.ModalResponse) { NSApp.stopModal(withCode: response); window?.orderOut(nil) }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard NSApp.modalWindow === sender else { return true }; finish(.cancel); return false
    }
    func run() -> ConnectionEdit? {
        guard let window else { return nil }
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(nameField)
        defer { passwordField.stringValue = ""; window.orderOut(nil) }
        return NSApp.runModal(for: window) == .OK ? result : nil
    }
}

@MainActor
func editConnection(_ existing: ConnectionProfile? = nil, colors: TerminalColorSettings = .shared) -> ConnectionEdit? {
    ConnectionEditorController(existing: existing, colors: colors).run()
}

@MainActor
final class SSHForwardListEditor: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private(set) var items: [SSHPortForward]
    private let table = NSTableView()
    init(items: [SSHPortForward]) {
        self.items = items; super.init(frame: .zero)
        let note = NSTextField(wrappingLabelWithString: L10n.text("connection_editor_controller.configure_local_remote_or_dynamic_socks_forwarding_the_requested"))
        for (id, title, width) in [("kind", L10n.text("common.type"), 110.0), ("source", L10n.text("connection_editor_controller.listening_port"), 100.0), ("target", L10n.text("connection_editor_controller.destination_host_port"), 340.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width; table.addTableColumn(column)
        }
        table.dataSource = self; table.delegate = self; table.rowHeight = 28; table.usesAlternatingRowBackgroundColors = true
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.documentView = table
        let buttons = NSStackView(views: [ActionButton(L10n.text("connection_editor_controller.add")) { [weak self] in self?.edit(nil) },
            ActionButton(L10n.text("connection_editor_controller.edit")) { [weak self] in guard let self, self.items.indices.contains(self.table.selectedRow) else { return }; self.edit(self.table.selectedRow) },
            ActionButton(L10n.text("common.delete")) { [weak self] in guard let self, self.items.indices.contains(self.table.selectedRow) else { return }; self.items.remove(at: self.table.selectedRow); self.table.reloadData() }])
        buttons.spacing = 8
        for view in [note, buttons, scroll] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            note.topAnchor.constraint(equalTo: topAnchor, constant: 20), note.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20), note.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            buttons.topAnchor.constraint(equalTo: note.bottomAnchor, constant: 12), buttons.leadingAnchor.constraint(equalTo: note.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 12), scroll.leadingAnchor.constraint(equalTo: note.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: note.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20)
        ])
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }; let item = items[row]
        switch tableColumn?.identifier.rawValue {
        case "kind": return label(item.kind.title)
        case "source": return label("127.0.0.1:\(item.listenPort)")
        default: return label(item.kind == .dynamic ? L10n.text("connection_editor_controller.socks_proxy") : "\(item.destinationHost):\(item.destinationPort)")
        }
    }
    private func edit(_ index: Int?) {
        let current = index.map { items[$0] } ?? SSHPortForward(kind: .local, listenPort: 8080)
        let kind = NSPopUpButton(frame: .zero, pullsDown: false); kind.addItems(withTitles: SSHPortForward.Kind.allCases.map(\.title))
        kind.selectItem(at: SSHPortForward.Kind.allCases.firstIndex(of: current.kind) ?? 0)
        let port = NSTextField(string: String(current.listenPort)), host = NSTextField(string: current.destinationHost)
        let targetPort = NSTextField(string: String(current.destinationPort))
        let form = NSGridView(views: [[label(L10n.text("common.type")), kind], [label(L10n.text("connection_editor_controller.listening_port")), port], [label(L10n.text("connection_editor_controller.destination_host")), host], [label(L10n.text("connection_editor_controller.destination_port")), targetPort]])
        form.columnSpacing = 12; form.rowSpacing = 10; form.frame.size = NSSize(width: 480, height: 150)
        host.widthAnchor.constraint(equalToConstant: 350).isActive = true
        let alert = NSAlert(); alert.messageText = L10n.text("connection_editor_controller.ssh_port_forwarding_2"); alert.informativeText = L10n.text("connection_editor_controller.dynamic_socks_forwarding_does_not_use_a_destination_host")
        alert.accessoryView = form; alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                guard let listen = Int(port.stringValue) else { throw ConfigurationError(L10n.text("connection_editor_controller.the_listening_port_must_be_an_integer")) }
                let type = SSHPortForward.Kind.allCases[max(0, kind.indexOfSelectedItem)]
                guard type == .dynamic || Int(targetPort.stringValue) != nil else { throw ConfigurationError(L10n.text("connection_editor_controller.the_destination_port_must_be_an_integer")) }
                let value = SSHPortForward(kind: type, listenPort: listen, destinationHost: host.stringValue, destinationPort: Int(targetPort.stringValue) ?? 22)
                var next = items; if let index { next[index] = value } else { next.append(value) }
                var options = ConnectionOptions(); options.forwards = next; try options.validate()
                items = next; table.reloadData(); return
            } catch { message(L10n.text("connection_editor_controller.invalid_port_forwarding_configuration"), error.localizedDescription) }
        }
    }
}
