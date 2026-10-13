import AppKit
import SessionCore

@MainActor
final class SSHKeyManagerController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let library: SSHKeyLibrary
    private let referencedPaths: [String]
    var referenceProvider: (() -> [String])?
    private let table = NSTableView()
    private let status = label("密钥只保存在本机；口令不会存入配置。", small: true)
    private let progress = NSProgressIndicator()
    private var records: [SSHKeyRecord] = []
    private var buttons: [NSButton] = []
    private var busy = false
    private var modal = false
    private var selectedPath: String?
    init(library: SSHKeyLibrary = .standard, referencedPaths: [String] = []) {
        self.library = library; self.referencedPaths = referencedPaths
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 840, height: 500),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "用户密钥管理"; window.isReleasedWhenClosed = false; window.delegate = self
        window.minSize = NSSize(width: 820, height: 420)
        for (id, title, width) in [("name", "名称", 180.0), ("type", "内容", 100.0), ("fingerprint", "算法 / 长度 / SHA256 指纹", 500.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width
            table.addTableColumn(column)
        }
        table.dataSource = self; table.delegate = self; table.rowHeight = 28; table.usesAlternatingRowBackgroundColors = true
        table.target = self; table.doubleAction = #selector(showProperties)
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.documentView = table
        let actions: [(String, () -> Void)] = [
            ("生成…", { [weak self] in self?.generate() }),
            ("导入私钥…", { [weak self] in self?.importKey(privateKey: true) }),
            ("导入公钥…", { [weak self] in self?.importKey(privateKey: false) }),
            ("属性 / 公钥…", { [weak self] in self?.showProperties() }),
            ("复制公钥", { [weak self] in self?.copyPublicKey() }),
            ("导出…", { [weak self] in self?.exportKey() }),
            ("删除…", { [weak self] in self?.remove() })
        ]
        buttons = actions.map { ActionButton($0.0, action: $0.1) }
        let toolbar = NSStackView(views: buttons); toolbar.spacing = 6
        let use = ActionButton("使用所选私钥") { [weak self] in self?.choose() }
        let close = ActionButton("关闭") { [weak self] in self?.finish() }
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
        reload(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func runSelection() -> String? {
        guard let window else { return nil }
        modal = true; selectedPath = nil; window.makeKeyAndOrderFront(nil)
        _ = NSApp.runModal(for: window); modal = false; window.orderOut(nil)
        return selectedPath
    }
    private var selected: SSHKeyRecord? { records.indices.contains(table.selectedRow) ? records[table.selectedRow] : nil }
    func refresh() { if !busy { reload(select: selected?.id) } }
    private func reload(select id: UUID? = nil) {
        do {
            records = try library.records(); table.reloadData()
            if let id, let index = records.firstIndex(where: { $0.id == id }) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        } catch { message("读取密钥库失败", error.localizedDescription) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { records.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard records.indices.contains(row) else { return nil }; let key = records[row]
        let text: String
        switch tableColumn?.identifier.rawValue {
        case "type": text = key.hasPrivateKey ? "公钥 + 私钥" : "仅公钥"
        case "fingerprint": text = key.fingerprint
        default: text = key.name
        }
        let field = label(text); field.toolTip = text; return field
    }
    private func perform(_ title: String, operation: @escaping @Sendable () throws -> SSHKeyRecord) {
        guard !busy else { return }
        busy = true; buttons.forEach { $0.isEnabled = false }; progress.startAnimation(nil); status.stringValue = title
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let outcome = Result { try operation() }
            // Also deliver while the key picker is inside NSApp.runModal(for:).
            RunLoop.main.perform(inModes: [.default, .modalPanel, .eventTracking]) { [self] in
                MainActor.assumeIsolated {
                    switch outcome {
                    case .success(let record): reload(select: record.id); status.stringValue = "完成：\(record.name)"
                    case .failure(let error): status.stringValue = "操作未完成"; message("密钥操作失败", error.localizedDescription)
                    }
                    busy = false; buttons.forEach { $0.isEnabled = true }; progress.stopAnimation(nil)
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
        let form = NSGridView(views: [[label("名称"), name], [label("算法"), algorithm], [label("注释"), comment], [label("加密口令"), secret], [label("确认口令"), confirmation]])
        form.rowSpacing = 10; form.columnSpacing = 12; form.frame.size = NSSize(width: 500, height: 180)
        name.widthAnchor.constraint(equalToConstant: 380).isActive = true
        let alert = NSAlert(); alert.messageText = "创建 SSH 密钥对"
        alert.informativeText = "调用系统 ssh-keygen；私钥使用口令加密，公钥用于服务器注册。不生成 DSA 或小于 2048 位的 RSA 密钥。"
        alert.accessoryView = form; alert.addButton(withTitle: "生成"); alert.addButton(withTitle: "取消")
        defer { secret.stringValue = ""; confirmation.stringValue = "" }
        while alert.runModal() == .alertFirstButtonReturn {
            guard secret.stringValue == confirmation.stringValue else { message("两次口令不一致"); continue }
            if secret.stringValue.isEmpty, !confirm("生成未加密的私钥？", "任何能够读取该文件的人都可能使用它登录服务器。建议设置加密口令。", accept: "仍然生成") { continue }
            let value = name.stringValue, note = comment.stringValue, passphrase = secret.stringValue
            let choice = SSHKeyLibrary.Algorithm.allCases[max(0, algorithm.indexOfSelectedItem)], library = self.library
            perform("正在生成密钥…") { try library.generate(name: value, algorithm: choice, comment: note, passphrase: passphrase) }
            return
        }
    }
    private func importKey(privateKey: Bool) {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = privateKey ? "导入 OpenSSH / PEM 私钥副本，不修改原文件。" : "导入单行 OpenSSH 公钥；仅公钥不能用于私钥认证。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let name = NSTextField(string: url.lastPathComponent), secret = NSSecureTextField()
        let form = NSGridView(views: privateKey ? [[label("名称"), name], [label("解密口令"), secret]] : [[label("名称"), name]])
        form.columnSpacing = 12; form.rowSpacing = 10; form.frame.size = NSSize(width: 480, height: privateKey ? 80 : 40)
        name.widthAnchor.constraint(equalToConstant: 360).isActive = true
        let alert = NSAlert(); alert.messageText = privateKey ? "导入私钥" : "导入公钥"
        alert.informativeText = "私钥口令仅用于验证并提取匹配公钥；不保存口令，不改变原私钥的加密方式。"
        alert.accessoryView = form; alert.addButton(withTitle: "导入"); alert.addButton(withTitle: "取消")
        defer { secret.stringValue = "" }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = name.stringValue, passphrase = secret.stringValue, library = self.library
        perform("正在验证并导入密钥…") { try library.importKey(from: url, name: value, privateKey: privateKey, passphrase: passphrase) }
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
            alert.informativeText = "\(selected.fingerprint)\n\n把下方公钥交给服务器管理员，或添加到目标用户的 ~/.ssh/authorized_keys。不要上传私钥。此窗口不会自动修改远端服务器。"
            alert.accessoryView = scroll; alert.addButton(withTitle: "关闭"); alert.addButton(withTitle: "复制公钥")
            if alert.runModal() == .alertSecondButtonReturn { copy(publicKey) }
        } catch { message("无法读取公钥", error.localizedDescription) }
    }
    private func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
    private func copyPublicKey() {
        guard !busy, let selected else { return }
        do { copy(try library.publicKey(selected)); status.stringValue = "公钥已复制" }
        catch { message("复制失败", error.localizedDescription) }
    }
    private func exportKey() {
        guard !busy, let selected else { return }
        let alert = NSAlert(); alert.messageText = "导出“\(selected.name)”"
        alert.informativeText = "公钥可以提供给服务器管理员；私钥必须妥善保管，导出后由你管理其安全性。"
        alert.addButton(withTitle: "导出公钥"); alert.addButton(withTitle: "取消")
        if selected.hasPrivateKey { alert.addButton(withTitle: "导出私钥…") }
        let choice = alert.runModal(); guard choice != .alertSecondButtonReturn else { return }
        let privateKey = choice == .alertThirdButtonReturn
        if privateKey, !confirm("确认导出私钥副本？", "私钥不会复制到剪贴板。导出文件保留原加密方式，请勿发送给他人或上传到代码仓库。", accept: "导出私钥") { return }
        let panel = NSSavePanel(); panel.message = "为保护原文件，导出不覆盖已有文件，请使用新的文件名。"; panel.nameFieldStringValue = "Docklark-key-\(selected.id.uuidString.prefix(8))" + (privateKey ? "" : ".pub")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Do not permit an export to overwrite any managed key or its metadata.
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        let root = library.directory.standardizedFileURL.resolvingSymlinksInPath().path
        guard !target.hasPrefix(root + "/"), target != root else { message("请选择密钥库以外的位置"); return }
        do {
            let data = try privateKey ? library.privateKeyData(selected) : Data(library.publicKey(selected).utf8)
            try SSHKeyLibrary.exportData(data, to: url)
            status.stringValue = "已导出\(privateKey ? "私钥" : "公钥")"
        } catch { message("导出失败", error.localizedDescription) }
    }
    private func remove() {
        guard !busy, let selected, confirm("删除密钥“\(selected.name)”？", "只删除 Docklark 管理的本机副本，不删除原导入文件或服务器公钥。此操作不可撤销。", accept: "删除") else { return }
        do { try library.remove(selected, referencedPaths: referenceProvider?() ?? referencedPaths); reload() }
        catch { message("密钥未删除", error.localizedDescription) }
    }
    private func choose() {
        guard !busy, let selected, selected.hasPrivateKey else { message("请选择包含私钥的记录"); return }
        do { _ = try library.privateKeyData(selected) }
        catch { message("无法使用私钥", error.localizedDescription); return }
        if modal { selectedPath = library.privateKeyURL(selected).path; finish() }
        else { message("使用私钥", "在连接属性中选择“私钥”认证，再从“密钥管理”选择这把密钥。") }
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
