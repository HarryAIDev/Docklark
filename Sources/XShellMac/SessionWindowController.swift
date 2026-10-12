import AppKit
import SessionCore

@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    let store: CatalogStore
    private(set) var sessions: [SSHSession] = []
    private var selectedID: UUID?
    private var closingIDs = Set<UUID>()
    private var runningState: [UUID: Bool] = [:]
    private var reconnectingIDs = Set<UUID>()
    private var searchController: TerminalSearchController?
    private var closeAfterExit = false
    private let favoriteBar = HorizontalBar()
    private let tabBar = HorizontalBar(height: 34)
    private let quickBar = HorizontalBar()
    private let terminalContainer = TerminalBackgroundView(frame: .zero)
    private let status = label("未连接", small: true)
    private let target = label("仅当前会话", small: true)
    private let transferLabel = label("拖拽文件到终端上传；远端 sz 下载。", small: true)
    private let progress = NSProgressIndicator()
    private let groups = NSPopUpButton(frame: .zero, pullsDown: false)
    private let composer = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 40))
    private let shell = NSButton(checkboxWithTitle: "已进入 Shell", target: nil, action: nil)
    private var cancelButton: NSButton!
    private var disconnectButton: NSButton!
    private var reconnectButton: NSButton!
    private var uploadButton: NSButton!
    private var sendButton: NSButton!
    private var executeButton: NSButton!
    private var stagedTarget: UUID?
    private var stagedDanger = false
    var onNewWindow: (() -> Void)?
    var onManageConnections: (() -> Void)?
    var onManageCommands: (() -> Void)?
    var onClosed: (() -> Void)?
    var onFocused: (() -> Void)?
    var onSessionChanged: (() -> Void)?
    var selected: SSHSession? { sessions.first { $0.id == selectedID } }
    var hasRunningSession: Bool { sessions.contains { $0.isRunning } }

    init(store: CatalogStore) {
        self.store = store
        let window = DocklarkWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Docklark · 运维工作台"; window.minSize = NSSize(width: 850, height: 500)
        window.isReleasedWhenClosed = false; window.delegate = self
        buildInterface(); reloadCatalog(); renderTabs(); refreshStatus(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(store:)") }
    func createConnection() {
        if let edit = editConnection(), store.upsert(edit) { open(edit.profile) }
    }
    func open(_ profile: ConnectionProfile, startImmediately: Bool = true, at insertionIndex: Int? = nil) {
        guard !closeAfterExit else { return }
        do {
            let next = try SSHSession(profile: profile)
            next.ownerWindow = window
            next.terminal.onReconnect = { [weak self, weak next] in if let id = next?.id { self?.reconnect(id) } }
            next.terminal.onDisconnect = { [weak self, weak next] in if let id = next?.id { self?.disconnect(id) } }
            next.terminal.onFind = { [weak self, weak next] in
                guard let self, let next else { return }
                self.activateSearchResult(next.id); self.showSearch()
            }
            next.onChanged = { [weak self, weak next] in
                guard let self, let next, self.sessions.contains(where: { $0 === next }) else { return }
                if self.runningState[next.id] != next.isRunning {
                    self.runningState[next.id] = next.isRunning; self.renderTabs()
                }
                self.refreshStatus()
            }
            next.onFinished = { [weak self, weak next] in
                guard let self, let next else { return }
                if self.reconnectingIDs.remove(next.id) != nil, !self.closeAfterExit {
                    let index = self.sessions.firstIndex(where: { $0.id == next.id })
                    let name = next.displayName, profile = next.profile
                    self.removeSession(next.id)
                    self.open(profile, at: index)
                    self.selected?.displayName = name
                }
                if self.closingIDs.remove(next.id) != nil { self.removeSession(next.id) }
                self.renderTabs(); self.refreshStatus(); self.onSessionChanged?()
                if self.closeAfterExit && !self.hasRunningSession { self.window?.performClose(nil) }
            }
            if let insertionIndex, insertionIndex <= sessions.count { sessions.insert(next, at: insertionIndex) }
            else { sessions.append(next) }
            select(next.id)
            if startImmediately { next.start() }
            onSessionChanged?()
        } catch { message("不能打开连接", error.localizedDescription) }
    }
    private func buildInterface() {
        guard let content = window?.contentView else { return }
        let new = ActionButton("＋ 新建连接") { [weak self] in self?.createConnection() }
        let manage = ActionButton("连接管理") { [weak self] in self?.onManageConnections?() }
        let newWindow = ActionButton("新窗口") { [weak self] in self?.onNewWindow?() }
        disconnectButton = ActionButton("断开") { [weak self] in self?.disconnectSelected() }
        reconnectButton = ActionButton("重连") { [weak self] in self?.reconnectSelected() }
        uploadButton = ActionButton("上传文件") { [weak self] in self?.selected?.requestUpload() }
        let rename = ActionButton("重命名标签") { [weak self] in self?.renameSelected() }
        shell.target = self; shell.action = #selector(toggleShell)
        shell.toolTip = "人工确认当前输入位置。登录、JumpServer 菜单、vim 等状态不要启用。只影响快捷命令，不会自动判断远端身份。"
        let toolbar = NSStackView(views: [new, manage, newWindow, disconnectButton, reconnectButton, uploadButton, rename, shell])
        toolbar.orientation = .horizontal; toolbar.spacing = 6
        toolbar.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        groups.target = self; groups.action = #selector(groupChanged)
        groups.widthAnchor.constraint(equalToConstant: 125).isActive = true
        let editCommands = ActionButton("管理命令") { [weak self] in self?.onManageCommands?() }
        let quickRow = NSStackView(views: [groups, quickBar, editCommands]); quickRow.spacing = 6
        quickBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        progress.isIndeterminate = false; progress.minValue = 0; progress.maxValue = 1
        progress.style = .bar; progress.widthAnchor.constraint(equalToConstant: 160).isActive = true
        cancelButton = ActionButton("取消传输") { [weak self] in self?.selected?.cancelTransfer() }
        let transferRow = NSStackView(views: [transferLabel, progress, cancelButton]); transferRow.spacing = 8
        transferLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        composer.isRichText = false; composer.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        composer.isAutomaticQuoteSubstitutionEnabled = false; composer.isAutomaticDashSubstitutionEnabled = false
        composer.isVerticallyResizable = true; composer.autoresizingMask = [.width]
        let composeScroll = NSScrollView(); composeScroll.documentView = composer
        composeScroll.hasVerticalScroller = true; composeScroll.borderType = .bezelBorder
        composeScroll.heightAnchor.constraint(equalToConstant: 44).isActive = true
        composeScroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sendButton = ActionButton("发送不回车") { [weak self] in self?.sendComposer(execute: false) }
        executeButton = ActionButton("执行 ⏎") { [weak self] in self?.sendComposer(execute: true) }
        let composeRow = NSStackView(views: [composeScroll, sendButton, executeButton]); composeRow.spacing = 6
        let footer = NSStackView(views: [transferRow, quickRow, target, composeRow])
        footer.orientation = .vertical; footer.alignment = .leading; footer.spacing = 3
        footer.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 5, right: 8)
        for row in [transferRow, quickRow, composeRow] { row.widthAnchor.constraint(equalTo: footer.widthAnchor, constant: -16).isActive = true }
        let views: [NSView] = [favoriteBar, toolbar, tabBar, terminalContainer, footer, status]
        for view in views { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        NSLayoutConstraint.activate([
            favoriteBar.topAnchor.constraint(equalTo: content.topAnchor), favoriteBar.leadingAnchor.constraint(equalTo: content.leadingAnchor), favoriteBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            toolbar.topAnchor.constraint(equalTo: favoriteBar.bottomAnchor), toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor), toolbar.heightAnchor.constraint(equalToConstant: 34),
            tabBar.topAnchor.constraint(equalTo: toolbar.bottomAnchor), tabBar.leadingAnchor.constraint(equalTo: content.leadingAnchor), tabBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            terminalContainer.topAnchor.constraint(equalTo: tabBar.bottomAnchor), terminalContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor), terminalContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            terminalContainer.bottomAnchor.constraint(equalTo: footer.topAnchor), terminalContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor), footer.trailingAnchor.constraint(equalTo: content.trailingAnchor), footer.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -3),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10), status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10), status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6)
        ])
    }
    func reloadCatalog() {
        let favorites: [NSView] = store.value.connections.filter(\.favorite).map { profile in
            let button = ActionButton(profile.name) { [weak self] in self?.open(profile) }
            button.toolTip = "\(profile.group) · \(profile.username)@\(profile.host):\(profile.port)"
            return button
        }
        favoriteBar.replace([label("★ 收藏", small: true)] + (favorites.isEmpty ? [label("通过连接管理添加收藏", small: true)] : favorites))
        let previous = groups.titleOfSelectedItem
        let all = ["全部命令"] + Array(Set(store.value.commands.map(\.group))).sorted()
        groups.removeAllItems(); groups.addItems(withTitles: all)
        if let previous, all.contains(previous) { groups.selectItem(withTitle: previous) }
        renderCommands()
    }
    private func renderCommands() {
        let group = groups.indexOfSelectedItem == 0 ? nil : groups.titleOfSelectedItem
        let values = store.value.commands.filter { group == nil || $0.group == group }
        let buttons: [NSView] = values.map { command in
            let button = ActionButton((command.dangerous ? "⚠ " : "") + command.name) { [weak self] in self?.useCommand(command) }
            button.toolTip = "\(command.group) · \(command.mode.title)\n\(command.text)"; return button
        }
        quickBar.replace(buttons.isEmpty ? [label("点击“管理命令”添加底部按钮", small: true)] : buttons)
    }
    @objc private func groupChanged() { renderCommands() }
    @objc private func toggleShell() {
        guard let selected, !selected.isTransferring else { shell.state = .off; return }
        selected.shellConfirmed = shell.state == .on; refreshStatus()
    }
    private func select(_ id: UUID) {
        selectedID = id; stagedTarget = nil; stagedDanger = false; composer.string = ""
        terminalContainer.subviews.forEach { $0.removeFromSuperview() }
        if let selected {
            selected.view.frame = terminalContainer.bounds; selected.view.autoresizingMask = [.width, .height]
            terminalContainer.addSubview(selected.view); window?.makeFirstResponder(selected.terminal)
        }
        renderTabs(); refreshStatus()
    }
    private func renderTabs() {
        var buttons: [NSView] = []
        for (index, session) in sessions.enumerated() {
            let button = ActionButton("\(session.isRunning ? "●" : "○") \(index + 1) \(session.displayName)") { [weak self] in self?.select(session.id) }
            button.setButtonType(.toggle); button.state = session.id == selectedID ? .on : .off
            button.toolTip = "\(session.configuration.endpointLabel)\n标签 ID：\(session.id.uuidString)"
            let close = ActionButton("×") { [weak self] in self?.closeTab(session.id) }; close.toolTip = "关闭此标签"
            let row = NSStackView(views: [button, close]); row.spacing = 0; buttons.append(row)
        }
        buttons.append(ActionButton("＋") { [weak self] in self?.onManageConnections?() })
        tabBar.replace(buttons)
        if sessions.isEmpty {
            terminalContainer.subviews.forEach { $0.removeFromSuperview() }
            let hint = NSTextField(wrappingLabelWithString: "Docklark\n\n从顶部收藏打开连接，或点击“新建连接”。\n\n同一入口可打开多个标签；⌘N 新建独立窗口。\n进入目标主机后拖拽文件上传，使用 sz 文件名下载。")
            hint.textColor = .secondaryLabelColor; hint.font = .systemFont(ofSize: 16)
            pin(hint, to: terminalContainer, inset: 30)
        }
    }
    private func refreshStatus() {
        guard let s = selected else {
            status.stringValue = "未连接 · 所有配置仅保存在本机"
            target.stringValue = "仅当前会话"; composer.string = ""; stagedTarget = nil
            [disconnectButton, reconnectButton, uploadButton, cancelButton, sendButton, executeButton].forEach { $0?.isEnabled = false }
            shell.state = .off; shell.isEnabled = false; progress.doubleValue = 0; transferLabel.stringValue = "拖拽文件到终端上传；远端 sz 下载。"
            window?.title = "Docklark · 运维工作台"; return
        }
        let dimensions = s.terminal.terminalDimensions
        status.stringValue = "\(s.configuration.endpointLabel)  |  \(s.statusText)  |  \(dimensions.cols)×\(dimensions.rows)  |  \(sessions.count) 个标签"
        let authenticationNote = s.configuration.authentication == .password ? "SSH 密码 / 验证码通过图形提示确认" : "密码 / 验证码按终端提示输入"
        target.stringValue = "仅当前标签：\(s.displayName) · \(s.id.uuidString.prefix(8))  |  \(authenticationNote)"
        transferLabel.stringValue = s.transferText.isEmpty ? "拖拽文件到此终端上传；目标主机和当前目录以终端为准。" : s.transferText
        transferLabel.toolTip = transferLabel.stringValue
        progress.doubleValue = s.transferFraction; cancelButton.isEnabled = s.isTransferring
        disconnectButton.isEnabled = s.isRunning && !s.isClosing
        reconnectButton.isEnabled = !s.isClosing
        uploadButton.isEnabled = s.isRunning && !s.isTransferring && !s.isClosing
        shell.isEnabled = s.isRunning && !s.isTransferring && !s.isClosing; shell.state = s.shellConfirmed ? .on : .off
        sendButton.isEnabled = s.canSendCommands; executeButton.isEnabled = s.canSendCommands
        window?.title = "\(s.displayName) · Docklark"
    }
    private func useCommand(_ command: QuickCommand) {
        guard let s = selected, s.canSendCommands else { message("请先确认输入位置", "完成登录并进入目标主机 shell 后，勾选工具栏“已进入 Shell”。文件传输期间不能发送命令。"); return }
        if command.mode == .preview {
            composer.string = command.text; stagedTarget = s.id; stagedDanger = command.dangerous
            window?.makeFirstResponder(composer)
        } else { deliver(command.text, to: s.id, execute: command.mode == .execute, dangerous: command.dangerous) }
    }
    private func sendComposer(execute: Bool) {
        guard let s = selected, stagedTarget == nil || stagedTarget == s.id else { message("目标会话已变化", "请重新选择快捷命令。"); return }
        deliver(composer.string, to: s.id, execute: execute, dangerous: stagedDanger)
    }
    private func deliver(_ text: String, to id: UUID, execute: Bool, dangerous: Bool) {
        guard let s = sessions.first(where: { $0.id == id }), s.canSendCommands, selectedID == id else { return }
        if dangerous && !confirm("向“\(s.displayName)”发送危险命令？", "\(s.configuration.endpointLabel)\n\n\(text.prefix(500))", accept: execute ? "确认执行" : "确认发送") { return }
        guard selectedID == id, s.canSendCommands else { message("会话状态已变化，未发送"); return }
        s.sendCommand(text, execute: execute)
    }
    func showSearch() {
        if searchController == nil { searchController = TerminalSearchController(workspace: self) }
        searchController?.present(prefill: selected?.terminal.getSelection())
    }
    func activateSearchResult(_ id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        if selectedID != id { select(id) }
    }
    func disconnectSelected() { if let id = selectedID { disconnect(id) } }
    private func disconnect(_ id: UUID) {
        guard let s = sessions.first(where: { $0.id == id }), s.isRunning,
              confirm("断开“\(s.displayName)”？", "只断开这个标签。传输中的临时文件将清理。", accept: "断开") else { return }
        s.disconnect(); refreshStatus()
    }
    func reconnectSelected() { if let id = selectedID { reconnect(id) } }
    private func reconnect(_ id: UUID) {
        guard let old = sessions.first(where: { $0.id == id }), !old.isClosing else { return }
        if old.isRunning {
            guard confirm("重新连接“\(old.displayName)”？", "将断开此标签并重新登录；正在进行的任务和传输不会自动恢复。其他标签不受影响。", accept: "重新连接") else { return }
            reconnectingIDs.insert(id); old.disconnect()
        } else {
            let index = sessions.firstIndex(where: { $0.id == id }), name = old.displayName
            removeSession(id); open(old.profile, at: index); selected?.displayName = name
            renderTabs(); refreshStatus()
        }
    }
    func renameSelected() {
        guard let s = selected else { return }
        let input = NSTextField(string: s.displayName); input.frame.size = NSSize(width: 320, height: 24)
        let alert = NSAlert(); alert.messageText = "重命名当前标签"; alert.informativeText = "只改变标签名称，不代表验证了最终资产身份。"; alert.accessoryView = input
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, name.utf8.count <= 256, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                s.displayName = name; renderTabs(); refreshStatus()
            }
        }
    }
    func closeSelected() { if let id = selectedID { closeTab(id) } else { window?.performClose(nil) } }
    private func closeTab(_ id: UUID) {
        guard let s = sessions.first(where: { $0.id == id }) else { return }
        if s.isRunning {
            guard confirm("关闭“\(s.displayName)”并断开？", "本标签的连接和传输会结束，其他标签不受影响。", accept: "关闭") else { return }
            closingIDs.insert(id); s.disconnect()
        } else { removeSession(id) }
    }
    private func removeSession(_ id: UUID) {
        let index = sessions.firstIndex(where: { $0.id == id }) ?? 0
        sessions.removeAll { $0.id == id }; runningState.removeValue(forKey: id)
        if selectedID == id {
            selectedID = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id
            if let selectedID { select(selectedID) }
        }
        renderTabs(); refreshStatus()
    }
    func selectRelative(_ delta: Int) {
        guard !sessions.isEmpty else { return }
        let index = sessions.firstIndex(where: { $0.id == selectedID }) ?? 0
        select(sessions[(index + delta + sessions.count) % sessions.count].id)
    }
    func stopSession() { reconnectingIDs.removeAll(); sessions.forEach { $0.disconnect() } }
    func windowDidBecomeKey(_ notification: Notification) { onFocused?() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasRunningSession else { return true }
        if closeAfterExit { return false }
        guard confirm("关闭此窗口的全部连接？", "此窗口的 \(sessions.count) 个标签将关闭；其他窗口不受影响。传输中的文件不会自动恢复。", accept: "断开并关闭") else { return false }
        closeAfterExit = true; stopSession(); return false
    }
    func windowWillClose(_ notification: Notification) { searchController?.window?.close(); onClosed?() }
}
