import AppKit
import SessionCore

/// A regular, non-resizable panel with fully constrained rows, not an oversized NSAlert grid.
@MainActor
final class ConnectionEditorController: NSWindowController, NSWindowDelegate {
    private let current: ConnectionProfile
    private let isNew: Bool
    private let colors: TerminalColorSettings
    let nameField = NSTextField()
    let hostField = NSTextField()
    let portField = NSTextField()
    let userField = NSTextField()
    let groupField = NSTextField()
    let authenticationPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let terminalColorPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let tabColorPicker: TabColorPicker
    let passwordField = NSSecureTextField()
    let keyField = NSTextField()
    private let favorite = NSButton(checkboxWithTitle: "显示在顶部收藏栏", target: nil, action: nil)
    private var pickButton: NSButton!
    private var clearButton: NSButton!
    private(set) var formRows: [NSView] = []
    private(set) var result: ConnectionEdit?

    init(existing: ConnectionProfile? = nil, colors: TerminalColorSettings = .shared) {
        current = existing ?? ConnectionProfile(authentication: .password)
        self.colors = colors; tabColorPicker = TabColorPicker(value: current.tabColorRGB)
        isNew = existing == nil
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 560),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = existing == nil ? "新建连接" : "编辑连接"
        panel.isReleasedWhenClosed = false; panel.delegate = self
        nameField.stringValue = current.name; hostField.stringValue = current.host
        portField.stringValue = String(current.port); userField.stringValue = current.username
        groupField.stringValue = current.group; keyField.stringValue = current.identityFile
        keyField.isEditable = false; keyField.isSelectable = true
        keyField.placeholderString = "请选择本机私钥文件"
        passwordField.placeholderString = isNew ? "输入 SSH 登录密码" : "留空保留该地址下已保存的密码"
        favorite.state = current.favorite ? .on : .off
        authenticationPicker.addItems(withTitles: SSHAuthenticationMethod.allCases.map(\.title))
        authenticationPicker.selectItem(at: SSHAuthenticationMethod.allCases.firstIndex(of: current.authenticationMethod) ?? 0)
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
        buildInterface(); authenticationChanged()
        panel.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(existing:)") }

    private func buildInterface() {
        guard let root = window?.contentView else { return }
        let intro = NSTextField(wrappingLabelWithString: "填写服务器或堡垒机的 SSH 地址，选择密码或私钥认证。无需区分直连 SSH 与 JumpServer 入口。")
        intro.font = .systemFont(ofSize: 12)
        let note = NSTextField(wrappingLabelWithString: "密码保存到 macOS 钥匙串，不写入连接配置。更换主机、端口或用户名时需重新输入；验证码仍须按服务端要求确认。")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        pickButton = ActionButton("选择私钥") { [weak self] in self?.chooseKey() }
        clearButton = ActionButton("清除") { [weak self] in self?.keyField.stringValue = "" }
        let keys = NSView()
        for view in [keyField, pickButton!, clearButton!] { view.translatesAutoresizingMaskIntoConstraints = false; keys.addSubview(view) }
        NSLayoutConstraint.activate([
            keyField.leadingAnchor.constraint(equalTo: keys.leadingAnchor),
            keyField.centerYAnchor.constraint(equalTo: keys.centerYAnchor),
            keyField.heightAnchor.constraint(equalToConstant: 24),
            keyField.trailingAnchor.constraint(equalTo: pickButton.leadingAnchor, constant: -6),
            pickButton.widthAnchor.constraint(equalToConstant: 80), pickButton.centerYAnchor.constraint(equalTo: keys.centerYAnchor),
            pickButton.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -6),
            clearButton.widthAnchor.constraint(equalToConstant: 52), clearButton.centerYAnchor.constraint(equalTo: keys.centerYAnchor),
            clearButton.trailingAnchor.constraint(equalTo: keys.trailingAnchor)
        ])
        let fields: [(String, NSView)] = [
            ("名称", nameField), ("主机", hostField), ("端口", portField),
            ("用户名", userField), ("分组", groupField), ("认证方式", authenticationPicker),
            ("密码", passwordField), ("私钥", keys), ("终端配色", terminalColorPicker), ("选项卡颜色", tabColorPicker), ("收藏", favorite)
        ]
        intro.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(intro)
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            intro.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            intro.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            intro.heightAnchor.constraint(equalToConstant: 36)
        ])
        var previous: NSView = intro
        for (title, field) in fields {
            let row = NSView(); row.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(row)
            let caption = label(title); caption.alignment = .right
            for child in [caption, field] { child.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(child) }
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: intro.leadingAnchor), row.trailingAnchor.constraint(equalTo: intro.trailingAnchor),
                row.topAnchor.constraint(equalTo: previous.bottomAnchor, constant: 8), row.heightAnchor.constraint(equalToConstant: 28),
                caption.leadingAnchor.constraint(equalTo: row.leadingAnchor), caption.widthAnchor.constraint(equalToConstant: 64),
                caption.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                field.leadingAnchor.constraint(equalTo: caption.trailingAnchor, constant: 12),
                field.trailingAnchor.constraint(equalTo: row.trailingAnchor), field.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                field.heightAnchor.constraint(equalToConstant: 26)
            ])
            formRows.append(row); previous = row
        }
        note.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(note)
        let cancel = ActionButton("取消") { [weak self] in self?.finish(.cancel) }
        cancel.keyEquivalent = "\u{1b}"
        let save = ActionButton("保存") { [weak self] in self?.save() }
        save.keyEquivalent = "\r"
        for view in [cancel, save] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            note.topAnchor.constraint(equalTo: previous.bottomAnchor, constant: 12),
            note.leadingAnchor.constraint(equalTo: intro.leadingAnchor), note.trailingAnchor.constraint(equalTo: intro.trailingAnchor),
            note.heightAnchor.constraint(equalToConstant: 36),
            save.trailingAnchor.constraint(equalTo: intro.trailingAnchor), save.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            save.widthAnchor.constraint(equalToConstant: 100), save.heightAnchor.constraint(equalToConstant: 32),
            cancel.trailingAnchor.constraint(equalTo: save.leadingAnchor, constant: -10), cancel.centerYAnchor.constraint(equalTo: save.centerYAnchor),
            cancel.widthAnchor.constraint(equalToConstant: 100), cancel.heightAnchor.constraint(equalToConstant: 32)
        ])
        window?.initialFirstResponder = nameField
        window?.recalculateKeyViewLoop()
    }

    @objc func authenticationChanged() {
        let method = selectedMethod
        passwordField.isEnabled = method == .password
        keyField.isEnabled = method == .privateKey
        pickButton.isEnabled = method == .privateKey; clearButton.isEnabled = method == .privateKey
        // Do not hide or remove rows: switching authentication never changes row geometry.
    }
    private var selectedMethod: SSHAuthenticationMethod {
        let index = authenticationPicker.indexOfSelectedItem
        return SSHAuthenticationMethod.allCases.indices.contains(index) ? SSHAuthenticationMethod.allCases[index] : .password
    }
    private func chooseKey() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true; panel.message = "只保存私钥路径，不保存私钥内容。"
        if panel.runModal() == .OK, let url = panel.url { keyField.stringValue = url.path }
    }
    private func save() {
        do {
            let method = selectedMethod
            guard tabColorPicker.isValid else { throw ConfigurationError("选项卡颜色请输入六位十六进制值，例如 #D9D9D9。") }
            let paletteID = terminalColorPicker.selectedItem?.representedObject as? String
            let legacy: SessionCore.TerminalColorScheme? = paletteID.map { id in
                if id == TerminalPalette.systemID { return .system }
                return colors.resolved(id: id, legacy: current.terminalColorScheme).isDark ? .dark : .light
            }
            let config = try SSHLaunchConfiguration(host: hostField.stringValue, port: portField.stringValue,
                username: userField.stringValue, identityFile: method == .privateKey ? keyField.stringValue : "",
                authentication: method)
            let profile = ConnectionProfile(id: current.id, name: nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                kind: current.kind, host: config.host, port: config.port, username: config.username,
                identityFile: config.identityFile ?? "", group: groupField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                favorite: favorite.state == .on, authentication: method,
                terminalColorScheme: legacy, terminalPaletteID: paletteID, tabColorRGB: tabColorPicker.value)
            try profile.validate()
            var password: String?
            if method == .password {
                if !passwordField.stringValue.isEmpty {
                    try SSHPasswordPolicy.validate(passwordField.stringValue); password = passwordField.stringValue
                } else if isNew || current.authenticationMethod != .password || current.credentialAccount != profile.credentialAccount {
                    throw ConfigurationError("请在此窗口输入该服务器的 SSH 登录密码。")
                }
            }
            result = ConnectionEdit(profile: profile, password: password)
            finish(.OK)
        } catch { message("请检查连接资料", error.localizedDescription) }
    }
    private func finish(_ response: NSApplication.ModalResponse) {
        NSApp.stopModal(withCode: response); window?.orderOut(nil)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard NSApp.modalWindow === sender else { return true }
        finish(.cancel); return false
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
