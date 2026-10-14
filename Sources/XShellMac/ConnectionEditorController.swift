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
    private let compression = NSButton(checkboxWithTitle: "启用 SSH 压缩", target: nil, action: nil)
    private let favorite = NSButton(checkboxWithTitle: "显示在顶部收藏栏", target: nil, action: nil)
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
        panel.title = existing == nil ? "新建连接" : "连接属性"
        panel.isReleasedWhenClosed = false; panel.delegate = self
        nameField.stringValue = current.name; hostField.stringValue = current.host
        portField.stringValue = String(current.port); userField.stringValue = current.username
        groupField.addItems(withObjectValues: Array(Set(groups + [current.group])).sorted())
        groupField.completes = true; groupField.stringValue = current.group
        keyField.stringValue = current.identityFile; keyField.isEditable = false; keyField.isSelectable = true
        keyField.placeholderString = "选择私钥文件，或从密钥管理中创建 / 导入"
        passwordField.placeholderString = isNew || requiresPassword || current.authenticationMethod != .password ? "输入 SSH 登录密码" : "留空保留该地址下已保存的密码"
        favorite.state = current.favorite ? .on : .off
        authenticationPicker.addItems(withTitles: Self.authenticationMethods.map(\.title))
        let method = current.authenticationMethod == .interactive
            ? (current.identityFile.isEmpty ? SSHAuthenticationMethod.password : .privateKey)
            : current.authenticationMethod
        authenticationPicker.selectItem(at: Self.authenticationMethods.firstIndex(of: method) ?? 0)
        authenticationPicker.target = self; authenticationPicker.action = #selector(authenticationChanged)
        terminalColorPicker.addItem(withTitle: "继承全局")
        for choice in colors.choices {
            terminalColorPicker.addItem(withTitle: choice.title); terminalColorPicker.lastItem?.representedObject = choice.id
        }
        if let selected = current.terminalPaletteID ?? current.terminalColorScheme.map(TerminalPalette.legacyID) {
            if let item = terminalColorPicker.itemArray.first(where: { $0.representedObject as? String == selected }) { terminalColorPicker.select(item) }
            else {
                terminalColorPicker.addItem(withTitle: "不可用方案（使用默认配色）")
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

    private func buildInterface() {
        guard let root = window?.contentView else { return }
        categoryTabs.tabViewType = .noTabsBezelBorder
        categoryPicker.segmentCount = 4; categoryPicker.trackingMode = .selectOne
        categoryPicker.segmentStyle = .rounded
        categoryPicker.target = self; categoryPicker.action = #selector(categoryChanged)
        categoryPicker.setAccessibilityLabel("连接设置分类")
        let basic = NSView(), advanced = NSView(), keyHelp = NSView()
        for (title, view) in [("连接与认证", basic), ("SSH / 保持活动", advanced), ("SSH / 隧道", forwardEditor as NSView), ("用户密钥", keyHelp)] {
            let item = NSTabViewItem(identifier: title); item.label = title; item.view = view; categoryTabs.addTabViewItem(item)
        }
        for (index, item) in categoryTabs.tabViewItems.enumerated() {
            categoryPicker.setLabel(item.label, forSegment: index)
            categoryPicker.setWidth(150, forSegment: index)
        }
        categoryPicker.selectedSegment = 0; categoryTabs.delegate = self
        buildBasic(basic); buildAdvanced(advanced)
        let help = NSTextField(wrappingLabelWithString: "密钥管理支持创建 Ed25519、RSA、ECDSA 密钥对，导入 OpenSSH / PEM 私钥或 OpenSSH 公钥，查看 SHA256 指纹、复制 / 导出公钥以及受保护的私钥导出。\n\n私钥保存在本机专用目录，口令不写入连接 JSON。加密私钥登录时仍按 OpenSSH 提示输入口令。\n\n仅导入公钥不能完成私钥认证；服务器需要注册匹配公钥。本程序不会自动修改服务器 authorized_keys。")
        let openKeys = ActionButton("打开用户密钥管理…") { [weak self] in self?.manageKeys() }
        for view in [help, openKeys] { view.translatesAutoresizingMaskIntoConstraints = false; keyHelp.addSubview(view) }
        NSLayoutConstraint.activate([
            help.leadingAnchor.constraint(equalTo: keyHelp.leadingAnchor, constant: 20), help.trailingAnchor.constraint(equalTo: keyHelp.trailingAnchor, constant: -20),
            help.topAnchor.constraint(equalTo: keyHelp.topAnchor, constant: 20),
            openKeys.topAnchor.constraint(equalTo: help.bottomAnchor, constant: 20), openKeys.leadingAnchor.constraint(equalTo: help.leadingAnchor)
        ])
        let cancel = ActionButton("取消") { [weak self] in self?.finish(.cancel) }; cancel.keyEquivalent = "\u{1b}"
        let connect = ActionButton("保存并连接") { [weak self] in self?.save(connect: true) }
        let save = ActionButton("保存") { [weak self] in self?.save() }; save.keyEquivalent = "\r"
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
            connect.widthAnchor.constraint(equalToConstant: 110), connect.heightAnchor.constraint(equalToConstant: 32),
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
        let intro = NSTextField(wrappingLabelWithString: "填写服务器或堡垒机的 SSH 地址。目录支持多级路径，例如：正式环境/华为云。协议为 SSH 2。")
        intro.font = .systemFont(ofSize: 12)
        let note = NSTextField(wrappingLabelWithString: "密码保存在 macOS 钥匙串。更换主机、端口或用户名须重新输入；复制连接不会复制密码。主机指纹与验证码仍需确认。")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        pickButton = ActionButton("选择文件") { [weak self] in self?.chooseKey() }
        clearButton = ActionButton("清除") { [weak self] in self?.keyField.stringValue = "" }
        keyManagerButton = ActionButton("密钥管理") { [weak self] in self?.manageKeys() }
        let keys = NSView()
        for view in [keyField, pickButton!, keyManagerButton!, clearButton!] { view.translatesAutoresizingMaskIntoConstraints = false; keys.addSubview(view) }
        NSLayoutConstraint.activate([
            keyField.leadingAnchor.constraint(equalTo: keys.leadingAnchor), keyField.centerYAnchor.constraint(equalTo: keys.centerYAnchor), keyField.heightAnchor.constraint(equalToConstant: 24),
            keyField.trailingAnchor.constraint(equalTo: pickButton.leadingAnchor, constant: -4),
            pickButton.widthAnchor.constraint(equalToConstant: 70), pickButton.centerYAnchor.constraint(equalTo: keys.centerYAnchor),
            pickButton.trailingAnchor.constraint(equalTo: keyManagerButton.leadingAnchor, constant: -4),
            keyManagerButton.widthAnchor.constraint(equalToConstant: 74), keyManagerButton.centerYAnchor.constraint(equalTo: keys.centerYAnchor),
            keyManagerButton.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -4),
            clearButton.widthAnchor.constraint(equalToConstant: 48), clearButton.centerYAnchor.constraint(equalTo: keys.centerYAnchor), clearButton.trailingAnchor.constraint(equalTo: keys.trailingAnchor)
        ])
        let fields: [(String, NSView)] = [("名称", nameField), ("主机", hostField), ("端口", portField), ("用户名", userField),
            ("目录", groupField), ("认证方式", authenticationPicker), ("密码", passwordField), ("私钥", keys),
            ("终端配色", terminalColorPicker), ("选项卡颜色", tabColorPicker), ("收藏", favorite)]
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
            caption.leadingAnchor.constraint(equalTo: row.leadingAnchor), caption.widthAnchor.constraint(equalToConstant: 104), caption.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: caption.trailingAnchor, constant: 12), field.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: row.centerYAnchor), field.heightAnchor.constraint(equalToConstant: 26)
        ])
        return row
    }
    private func buildAdvanced(_ root: NSView) {
        let intro = NSTextField(wrappingLabelWithString: "这些设置会传递给系统 OpenSSH；保活间隔为 0 表示关闭保活。更改只对新建立的会话生效。")
        intro.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(intro)
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: root.topAnchor, constant: 20), intro.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            intro.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20), intro.heightAnchor.constraint(equalToConstant: 42)
        ])
        var previous: NSView = intro
        for (title, field) in [("连接超时（秒）", timeout as NSView), ("保活间隔（秒）", aliveInterval), ("失败次数上限", aliveCount), ("压缩", compression)] {
            previous = makeRow(title, field: field, root: root, previous: previous)
        }
        let caption = label("连接说明（不会作为命令执行；不要填写密码或私钥）")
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
        panel.message = "选择现有私钥；只保存绝对路径。创建、验证或导入密钥请使用密钥管理。"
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
        guard !text.isEmpty, text.allSatisfy({ $0 >= "0" && $0 <= "9" }), let value = Int(text) else { throw ConfigurationError("\(label)必须为整数。") }
        return value
    }
    private func save(connect: Bool = false) {
        do {
            let method = selectedMethod
            guard tabColorPicker.isValid else { throw ConfigurationError("选项卡颜色请输入六位十六进制值，例如 #D9D9D9。") }
            let paletteID = terminalColorPicker.selectedItem?.representedObject as? String
            let legacy: SessionCore.TerminalColorScheme? = paletteID.map { id in
                if id == TerminalPalette.systemID { return .system }
                return colors.resolved(id: id, legacy: current.terminalColorScheme).isDark ? .dark : .light
            }
            var options = current.sshOptions ?? ConnectionOptions()
            options.connectTimeout = try integer(timeout, label: "连接超时")
            options.keepAliveInterval = try integer(aliveInterval, label: "保活间隔")
            options.keepAliveCount = try integer(aliveCount, label: "保活失败次数")
            options.compression = compression.state == .on; options.forwards = forwardEditor.items
            let config = try SSHLaunchConfiguration(host: hostField.stringValue, port: portField.stringValue, username: userField.stringValue,
                identityFile: method == .privateKey ? keyField.stringValue : "", authentication: method, options: options)
            var profile = current
            profile.name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.host = config.host; profile.port = config.port; profile.username = config.username
            profile.identityFile = config.identityFile ?? ""; profile.authentication = method
            profile.group = groupField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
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
                    throw ConfigurationError("请在此窗口输入该服务器的 SSH 登录密码；复制连接需重新输入密码。")
                }
            }
            result = ConnectionEdit(profile: profile, password: password, connectAfterSave: connect); finish(.OK)
        } catch { message("请检查连接资料", error.localizedDescription) }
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
        let note = NSTextField(wrappingLabelWithString: "配置本地、远程或动态 SOCKS 转发。请求监听 127.0.0.1，端口为 1024～65535；远程实际绑定受服务端 GatewayPorts 控制。请核对服务端策略，转发建立失败会终止本次 SSH 连接。")
        for (id, title, width) in [("kind", "类型", 110.0), ("source", "监听端口", 100.0), ("target", "目标主机 : 端口", 340.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width; table.addTableColumn(column)
        }
        table.dataSource = self; table.delegate = self; table.rowHeight = 28; table.usesAlternatingRowBackgroundColors = true
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.documentView = table
        let buttons = NSStackView(views: [ActionButton("添加…") { [weak self] in self?.edit(nil) },
            ActionButton("编辑…") { [weak self] in guard let self, self.items.indices.contains(self.table.selectedRow) else { return }; self.edit(self.table.selectedRow) },
            ActionButton("删除") { [weak self] in guard let self, self.items.indices.contains(self.table.selectedRow) else { return }; self.items.remove(at: self.table.selectedRow); self.table.reloadData() }])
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
        default: return label(item.kind == .dynamic ? "SOCKS 代理" : "\(item.destinationHost):\(item.destinationPort)")
        }
    }
    private func edit(_ index: Int?) {
        let current = index.map { items[$0] } ?? SSHPortForward(kind: .local, listenPort: 8080)
        let kind = NSPopUpButton(frame: .zero, pullsDown: false); kind.addItems(withTitles: SSHPortForward.Kind.allCases.map(\.title))
        kind.selectItem(at: SSHPortForward.Kind.allCases.firstIndex(of: current.kind) ?? 0)
        let port = NSTextField(string: String(current.listenPort)), host = NSTextField(string: current.destinationHost)
        let targetPort = NSTextField(string: String(current.destinationPort))
        let form = NSGridView(views: [[label("类型"), kind], [label("监听端口"), port], [label("目标主机"), host], [label("目标端口"), targetPort]])
        form.columnSpacing = 12; form.rowSpacing = 10; form.frame.size = NSSize(width: 480, height: 150)
        host.widthAnchor.constraint(equalToConstant: 350).isActive = true
        let alert = NSAlert(); alert.messageText = "SSH 隧道"; alert.informativeText = "动态 SOCKS 不使用目标主机和目标端口。"
        alert.accessoryView = form; alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                guard let listen = Int(port.stringValue) else { throw ConfigurationError("监听端口必须是整数。") }
                let type = SSHPortForward.Kind.allCases[max(0, kind.indexOfSelectedItem)]
                guard type == .dynamic || Int(targetPort.stringValue) != nil else { throw ConfigurationError("目标端口必须是整数。") }
                let value = SSHPortForward(kind: type, listenPort: listen, destinationHost: host.stringValue, destinationPort: Int(targetPort.stringValue) ?? 22)
                var next = items; if let index { next[index] = value } else { next.append(value) }
                var options = ConnectionOptions(); options.forwards = next; try options.validate()
                items = next; table.reloadData(); return
            } catch { message("隧道配置无效", error.localizedDescription) }
        }
    }
}
