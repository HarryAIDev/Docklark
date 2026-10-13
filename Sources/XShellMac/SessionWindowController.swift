import AppKit
import SessionCore

@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    let store: CatalogStore
    let recents: RecentConnectionsStore
    let colorSettings: TerminalColorSettings
    let opacitySettings: WindowOpacitySettings
    private let allowsConnections: Bool
    private(set) var layout = WorkspaceLayout()
    private var storage: [UUID: WorkspaceTabContent] = [:]
    private(set) var panes: [UUID: SessionPaneController] = [:]
    private var closingIDs = Set<UUID>()
    private var runningState: [UUID: String] = [:]
    private(set) var searchController: TerminalSearchController?
    private(set) var closeAfterExit = false
    private var isClosed = false
    private let favoriteBar = HorizontalBar()
    let layoutContainer = NSView()
    private let contentController = NSViewController()
    private var layoutController: NSViewController?
    private var disconnectButton: NSButton!
    private var reconnectButton: NSButton!
    private var uploadButton: NSButton!
    var onNewWindow: (() -> Void)?
    var onCreateDetachedWindow: (() -> SessionWindowController?)?
    var onManageConnections: (() -> Void)?
    var onManageCommands: (() -> Void)?
    var onClosed: (() -> Void)?
    var onFocused: (() -> Void)?
    var onSessionChanged: (() -> Void)?
    var sessions: [SSHSession] { layout.tabs.compactMap { storage[$0]?.session } }
    var selectedTabID: UUID? { layout.pane(layout.activePane)?.selected }
    var selected: SSHSession? { selectedTabID.flatMap { storage[$0]?.session } }
    var hasRunningSession: Bool { sessions.contains { $0.isRunning } }
    var acceptsSessionMoves: Bool { !isClosed && !closeAfterExit && window?.attachedSheet == nil && NSApp.modalWindow == nil }

    init(store: CatalogStore, allowsConnections: Bool = true, recents: RecentConnectionsStore = .shared, showsStartPage: Bool = true,
         colors: TerminalColorSettings = .shared, opacity: WindowOpacitySettings = .shared) {
        self.store = store; self.allowsConnections = allowsConnections; self.recents = recents
        colorSettings = colors; opacitySettings = opacity
        let window = DocklarkWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Docklark · 运维工作台"; window.minSize = NSSize(width: 850, height: 500)
        window.isReleasedWhenClosed = false; window.delegate = self; window.tabbingMode = .disallowed
        contentController.view = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820))
        window.contentViewController = contentController
        buildInterface()
        if showsStartPage { insertHome() }
        rebuildLayout(); reloadCatalog(); refreshAll(); window.center()
        window.initialFirstResponder = selectedTabID.flatMap { storage[$0]?.home?.addressField }
        SessionMoveCoordinator.shared.register(self)
        opacitySettings.register(window)
        NotificationCenter.default.addObserver(self, selector: #selector(catalogChanged(_:)), name: CatalogStore.changed, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("Use init(store:)") }
    func session(_ id: UUID) -> SSHSession? { storage[id]?.session }
    func tab(_ id: UUID) -> WorkspaceTabContent? { storage[id] }
    private func insertHome() {
        let home = QuickStartController(workspace: self)
        storage[home.id] = .home(home); layout.insert(home.id, in: layout.activePane)
    }
    func addHomeTab() {
        guard !closeAfterExit, !isClosed else { return }
        insertHome(); refreshAll(); focusSelected(); searchController?.workspaceChanged()
    }
    func focusSelected() {
        if let selected { window?.makeFirstResponder(selected.terminal) }
        else if let id = selectedTabID { storage[id]?.home?.focus() }
    }
    func createConnection() { if let edit = editConnection(colors: colorSettings), store.upsert(edit) { open(edit.profile) } }
    func open(_ profile: ConnectionProfile, startImmediately: Bool = true, at insertionIndex: Int? = nil) {
        guard !closeAfterExit else { return }
        do {
            let next = try SSHSession(profile: profile, colors: colorSettings)
            let homeID = insertionIndex == nil ? selectedTabID.flatMap { storage[$0]?.home?.id } : nil
            if let homeID { next.tabAppearance.colorOverride = storage[homeID]?.appearance.colorOverride }
            let index = insertionIndex ?? homeID.flatMap { layout.pane(layout.activePane)?.tabs.firstIndex(of: $0) }
            storage[next.id] = .ssh(next); bind(next)
            layout.insert(next.id, in: layout.activePane, at: index)
            if let homeID { storage.removeValue(forKey: homeID); layout.remove(homeID) }
            refreshAll(); select(next.id)
            if startImmediately && allowsConnections {
                recents.record(profile, catalog: store.value); next.start()
            }
            searchController?.workspaceChanged(); onSessionChanged?()
        } catch { message("不能打开连接", error.localizedDescription) }
    }
    private func bind(_ session: SSHSession) {
        session.ownerWindow = window
        let currentProfile = store.value.connections.first(where: { $0.id == session.profile.id }) ?? session.profile
        session.terminal.configureColors(id: currentProfile.terminalPaletteID, legacy: currentProfile.terminalColorScheme)
        session.tabAppearance.connectionColor = currentProfile.tabColorRGB
        session.terminal.onReconnect = { [weak self, weak session] in if let id = session?.id { self?.reconnect(id) } }
        session.terminal.onDisconnect = { [weak self, weak session] in if let id = session?.id { self?.disconnect(id) } }
        session.terminal.onFind = { [weak self, weak session] in
            guard let self, let session else { return }; self.activateSearchResult(session.id); self.showSearch()
        }
        session.onOutputChanged = { [weak self] in self?.searchController?.outputChanged() }
        session.onChanged = { [weak self, weak session] in
            guard let self, let session, self.storage[session.id]?.session === session else { return }
            let presentation = "\(session.state)|\(session.displayName)|\(session.endpointLabel)"
            if self.runningState[session.id] != presentation {
                self.runningState[session.id] = presentation; self.refreshAll()
            } else { self.refreshStatus() }
        }
        session.onFinished = { [weak self, weak session] in
            guard let self, let session, self.storage[session.id]?.session === session else { return }
            self.closingIDs.remove(session.id)
            if session.state == .closed { self.removeSession(session.id) }
            self.refreshAll(); self.onSessionChanged?()
            if self.closeAfterExit && !self.hasRunningSession { self.window?.performClose(nil) }
        }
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
        let toolbar = NSStackView(views: [new, manage, newWindow, disconnectButton, reconnectButton, uploadButton, rename])
        toolbar.spacing = 6; toolbar.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        for view in [favoriteBar, toolbar, layoutContainer] { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        NSLayoutConstraint.activate([
            favoriteBar.topAnchor.constraint(equalTo: content.topAnchor), favoriteBar.leadingAnchor.constraint(equalTo: content.leadingAnchor), favoriteBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            toolbar.topAnchor.constraint(equalTo: favoriteBar.bottomAnchor), toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor), toolbar.heightAnchor.constraint(equalToConstant: 34),
            layoutContainer.topAnchor.constraint(equalTo: toolbar.bottomAnchor), layoutContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            layoutContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor), layoutContainer.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
    }
    func rebuildLayout() {
        let ids = Set(layout.panes.map(\.id))
        panes = panes.filter { ids.contains($0.key) }
        for state in layout.panes where panes[state.id] == nil { panes[state.id] = SessionPaneController(id: state.id, workspace: self) }
        // Native split controllers own their layout constraints and divider tracking.
        // Reparent only controllers/views; SSHSession and PTY objects stay untouched.
        layoutController?.removeFromParent()
        for pane in panes.values { pane.removeFromParent(); pane.view.removeFromSuperview() }
        layoutController = nil
        layoutContainer.subviews.forEach { $0.removeFromSuperview() }
        func build(_ node: WorkspaceNode) -> NSViewController {
            switch node {
            case .pane(let pane): return panes[pane.id]!
            case .split(let id, let horizontal, let ratio, let first, let second):
                let split = WorkspaceSplitController(horizontal: horizontal, ratio: ratio,
                    first: build(first), second: build(second),
                    firstMinimum: first.minimumSize, secondMinimum: second.minimumSize)
                split.onRatioChanged = { [weak self] ratio in self?.layout.setRatio(ratio, for: id) }
                return split
            }
        }
        let root = build(layout.root); layoutController = root
        contentController.addChild(root)
        pin(root.view, to: layoutContainer)
        let minimum = layout.root.minimumSize
        window?.contentMinSize = NSSize(width: max(850, minimum.width), height: max(470, minimum.height + 66))
        refreshAll()
    }
    func reloadCatalog() {
        if store.loadError == nil { recents.reconcile(with: store.value) }
        for session in sessions {
            if let profile = store.value.connections.first(where: { $0.id == session.profile.id }) {
                session.terminal.configureColors(id: profile.terminalPaletteID, legacy: profile.terminalColorScheme)
                session.tabAppearance.connectionColor = profile.tabColorRGB
            }
        }
        storage.values.compactMap(\.home).forEach { $0.reload() }
        let favorites: [NSView] = store.value.connections.filter(\.favorite).map { profile in
            let button = ActionButton(profile.name) { [weak self] in self?.open(profile) }
            button.toolTip = "\(profile.group) · \(profile.username)@\(profile.host):\(profile.port)"; return button
        }
        favoriteBar.replace([label("★ 收藏", small: true)] + (favorites.isEmpty ? [label("通过连接管理添加收藏", small: true)] : favorites))
        panes.values.forEach { $0.reloadCatalog() }
        refreshAll()
    }
    @objc private func catalogChanged(_ notification: Notification) {
        guard let source = notification.object as? CatalogStore, source === store else { return }
        reloadCatalog()
    }
    func savedProfile(for tabID: UUID) -> ConnectionProfile? {
        guard let session = storage[tabID]?.session else { return nil }
        return store.value.connections.first { $0.id == session.profile.id }
    }
    func setTabColor(_ rgb: UInt32?, for tabID: UUID) {
        guard let tab = storage[tabID], rgb == nil || rgb! <= 0xFFFFFF else { return }
        tab.appearance.colorOverride = rgb; refreshAll()
    }
    @discardableResult
    func saveTabColorAsDefault(_ tabID: UUID) -> Bool {
        guard let tab = storage[tabID], let profile = savedProfile(for: tabID) else { return false }
        let color = tab.appearance.color
        guard store.modify({ catalog in
            if let index = catalog.connections.firstIndex(where: { $0.id == profile.id }) { catalog.connections[index].tabColorRGB = color }
        }) else { return false }
        tab.appearance.colorOverride = nil; refreshAll(); return true
    }
    func chooseTabColor(_ tabID: UUID) {
        guard let tab = storage[tabID] else { return }
        let editor = ColorValueEditor(tab.appearance.color ?? WorkspaceTabAppearance.defaultRGB)
        let alert = NSAlert(); alert.messageText = "选项卡颜色"; alert.informativeText = "选择颜色或输入 #RRGGBB，仅修改此标签。"
        editor.frame = NSRect(x: 0, y: 0, width: 180, height: 30); alert.accessoryView = editor
        alert.addButton(withTitle: "确定"); alert.addButton(withTitle: "取消")
        while alert.runModal() == .alertFirstButtonReturn {
            if let rgb = editor.rgb { setTabColor(rgb, for: tabID); return }
            message("颜色格式不正确", "请输入六位十六进制颜色，例如 #D9D9D9。")
        }
    }
    func activatePane(_ id: UUID) { layout.activate(id); onFocused?(); refreshStatus(); searchController?.workspaceChanged() }
    func select(_ id: UUID, focusTerminal: Bool = true) {
        guard storage[id] != nil else { return }
        let changed = selectedTabID != id
        layout.select(id); onFocused?(); refreshAll()
        if focusTerminal { focusSelected() }
        if changed { searchController?.workspaceChanged() }
    }
    private func refreshAll() { panes.values.forEach { $0.refresh() }; refreshStatus() }
    private func refreshStatus() {
        panes.values.forEach { $0.refreshStatus() }
        let s = selected
        disconnectButton.isEnabled = s?.canDisconnect == true
        reconnectButton.isEnabled = s != nil && s?.isClosing == false
        uploadButton.isEnabled = s?.canUpload == true
        window?.title = s.map { "\($0.displayName) · Docklark" } ?? "Docklark · 运维工作台"
    }
    func showSearch() {
        guard !sessions.isEmpty else { return }
        if searchController == nil { searchController = TerminalSearchController(workspace: self) }
        searchController?.present(prefill: selected?.terminal.getSelection())
    }
    func activateSearchResult(_ id: UUID) { select(id, focusTerminal: false) }
    func disconnectSelected() { if let id = selected?.id { disconnect(id) } }
    private func disconnect(_ id: UUID) {
        guard let s = storage[id]?.session, s.canDisconnect,
              confirm("断开“\(s.displayName)”？", "只断开这个标签。传输中的临时文件将清理。", accept: "断开") else { return }
        s.disconnect(); refreshStatus()
    }
    func reconnectSelected() { if let id = selected?.id { reconnect(id) } }
    private func reconnect(_ id: UUID) {
        guard let session = storage[id]?.session, !session.isClosing, allowsConnections else { return }
        if session.isRunning {
            guard confirm("重新连接“\(session.displayName)”？", "将结束当前终端进程，按本标签最近的 SSH 目标重新登录；正在进行的任务和传输不会自动恢复。", accept: "重新连接") else { return }
        }
        session.reconnect(); refreshAll()
    }
    func renameSelected() {
        guard let s = selected else { return }
        let input = NSTextField(string: s.displayName); input.frame.size = NSSize(width: 320, height: 24)
        let alert = NSAlert(); alert.messageText = "重命名当前标签"; alert.informativeText = "只改变标签名称，不代表验证了最终资产身份。"; alert.accessoryView = input
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, name.utf8.count <= 256, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                s.displayName = name; refreshAll()
            }
        }
    }
    func closeSelected() { if let id = selectedTabID { closeTab(id) } else { window?.performClose(nil) } }
    func closeTab(_ id: UUID) {
        guard let entry = storage[id] else { return }
        guard let s = entry.session else { removeSession(id); return }
        if s.isRunning {
            guard confirm("关闭“\(s.displayName)”并断开？", "本标签的连接和传输会结束，其他标签不受影响。", accept: "关闭") else { return }
            closingIDs.insert(id); s.close()
        } else { s.close() }
    }
    private func removeSession(_ id: UUID) {
        let entry = storage.removeValue(forKey: id)
        if let terminal = entry?.session?.terminal { terminal.colorSettings.unregister(terminal) }
        entry?.session?.view.removeFromSuperview(); entry?.home?.view.removeFromSuperview(); runningState.removeValue(forKey: id)
        layout.remove(id)
        if layout.tabs.isEmpty, !closeAfterExit, !isClosed { insertHome() }
        rebuildLayout(); focusSelected(); searchController?.workspaceChanged()
    }
    func selectRelative(_ delta: Int) {
        guard let pane = layout.pane(layout.activePane), !pane.tabs.isEmpty else { return }
        let index = pane.tabs.firstIndex(of: pane.selected ?? UUID()) ?? 0
        select(pane.tabs[(index + delta + pane.tabs.count) % pane.tabs.count])
    }
    func canMove(_ id: UUID) -> Bool {
        acceptsSessionMoves && storage[id] != nil && storage[id]?.session?.isClosing != true && !closingIDs.contains(id)
    }
    func applyMovedLayout(_ next: WorkspaceLayout, removing id: UUID? = nil, receiving entry: WorkspaceTabContent? = nil) {
        if let id, let entry = storage.removeValue(forKey: id) {
            if let old = entry.session {
                searchController?.sessionWillLeave(id)
                old.terminal.clearSearchHighlights(); old.view.removeFromSuperview(); runningState.removeValue(forKey: id)
                old.onChanged = nil; old.onFinished = nil; old.onOutputChanged = nil
            }
            entry.home?.view.removeFromSuperview()
        }
        if let entry {
            storage[entry.id] = entry
            if let session = entry.session { bind(session) }
            if let home = entry.home { home.workspace = self; home.reload() }
        }
        layout = next; rebuildLayout()
        searchController?.workspaceChanged()
    }
    func completeMove(closeIfEmpty: Bool) {
        onSessionChanged?()
        if closeIfEmpty && layout.tabs.isEmpty { window?.close() }
        else { focusSelected() }
    }
    func stopSession() { sessions.forEach { $0.close() } }
    func windowDidBecomeKey(_ notification: Notification) { onFocused?() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasRunningSession else { return true }
        if closeAfterExit { return false }
        guard confirm("关闭此窗口的全部连接？", "此窗口的 \(sessions.count) 个标签将关闭；其他窗口不受影响。", accept: "断开并关闭") else { return false }
        closeAfterExit = true; stopSession(); return false
    }
    func windowWillClose(_ notification: Notification) {
        if let window { opacitySettings.unregister(window) }
        sessions.forEach { $0.terminal.colorSettings.unregister($0.terminal) }
        isClosed = true; stopSession(); searchController?.window?.close(); SessionMoveCoordinator.shared.unregister(self); onClosed?()
    }
}

@MainActor
final class WorkspaceSplitController: NSSplitViewController {
    private let initialRatio: Double
    private var initializingPosition = true
    private var dividerHandle: NSView?
    var onRatioChanged: ((Double) -> Void)?
    init(horizontal: Bool, ratio: Double, first: NSViewController, second: NSViewController,
         firstMinimum: (width: Double, height: Double), secondMinimum: (width: Double, height: Double)) {
        initialRatio = ratio
        super.init(nibName: nil, bundle: nil)
        splitView = WorkspaceSplitSurface()
        splitView.isVertical = horizontal; splitView.dividerStyle = .thin
        for (controller, minimum) in [(first, firstMinimum), (second, secondMinimum)] {
            let item = NSSplitViewItem(viewController: controller)
            item.minimumThickness = horizontal ? minimum.width : minimum.height
            item.canCollapse = false
            addSplitViewItem(item)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(dividerChanged),
            name: NSSplitView.didResizeSubviewsNotification, object: splitView)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private var available: CGFloat { (splitView.isVertical ? splitView.bounds.width : splitView.bounds.height) - splitView.dividerThickness }
    private func installDividerHandle() {
        // Keep the thin visual divider, but give mouse/keyboard users a ten-point handle.
        // Explicit hit testing also prevents terminal views from claiming its edge pixels.
        splitView.arrangesAllSubviews = false
        let handle = SplitDividerHandle(split: splitView)
        handle.translatesAutoresizingMaskIntoConstraints = false; splitView.addSubview(handle)
        dividerHandle = handle
        let firstView = splitView.arrangedSubviews[0]
        if splitView.isVertical {
            NSLayoutConstraint.activate([
                handle.centerXAnchor.constraint(equalTo: firstView.trailingAnchor, constant: 0.5),
                handle.widthAnchor.constraint(equalToConstant: 10),
                handle.topAnchor.constraint(equalTo: splitView.topAnchor), handle.bottomAnchor.constraint(equalTo: splitView.bottomAnchor)
            ])
        } else {
            NSLayoutConstraint.activate([
                handle.centerYAnchor.constraint(equalTo: firstView.bottomAnchor, constant: 0.5),
                handle.heightAnchor.constraint(equalToConstant: 10),
                handle.leadingAnchor.constraint(equalTo: splitView.leadingAnchor), handle.trailingAnchor.constraint(equalTo: splitView.trailingAnchor)
            ])
        }
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        guard splitView.arrangedSubviews.count == 2 else { return }
        if dividerHandle == nil { installDividerHandle() }
        guard initializingPosition, view.window != nil,
              available >= splitViewItems.reduce(0, { $0 + $1.minimumThickness }) else { return }
        splitView.setPosition(available * initialRatio, ofDividerAt: 0)
        initializingPosition = false; dividerChanged()
    }
    @objc private func dividerChanged() {
        guard !initializingPosition, splitView.arrangedSubviews.count == 2, available > 0 else { return }
        let first = splitView.arrangedSubviews[0].frame
        onRatioChanged?((splitView.isVertical ? first.width : first.height) / available)
    }
}

@MainActor
final class WorkspaceSplitSurface: NSSplitView {
    private var handle: SplitDividerHandle? { subviews.compactMap { $0 as? SplitDividerHandle }.first }
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let handle, handle.frame.contains(convert(point, from: superview)) { return handle }
        return super.hitTest(point)
    }
    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren() ?? []
        return handle.map { children + [$0] } ?? children
    }
    nonisolated override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard Thread.isMainThread else { return super.accessibilityHitTest(point) }
        let match: SplitDividerHandle? = MainActor.assumeIsolated {
            guard let handle, handle.accessibilityFrame().contains(point) else { return nil }
            return handle
        }
        return match ?? super.accessibilityHitTest(point)
    }
}

@MainActor
final class SplitDividerHandle: NSView {
    private weak var split: NSSplitView?
    init(split: NSSplitView) {
        self.split = split; super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.splitter)
        setAccessibilityLabel("调整分屏比例"); setAccessibilityEnabled(true)
    }
    required init?(coder: NSCoder) { fatalError("Use init(split:)") }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: split?.isVertical == true ? .resizeLeftRight : .resizeUpDown) }
    override func mouseDown(with event: NSEvent) {
        guard let split, let window, let first = split.arrangedSubviews.first else { return }
        let original = split.isVertical ? first.frame.width : first.frame.height
        window.makeFirstResponder(self)
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
                                          until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            if next.type == .keyDown {
                if next.keyCode == 53 { split.setPosition(original, ofDividerAt: 0); return }
                continue
            }
            let point = split.convert(next.locationInWindow, from: nil)
            split.setPosition(split.isVertical ? point.x : (split.isFlipped ? point.y : split.bounds.height - point.y), ofDividerAt: 0)
            if next.type == .leftMouseUp { return }
        }
    }
    override func keyDown(with event: NSEvent) {
        guard let split, let first = split.arrangedSubviews.first else { return }
        let delta: CGFloat
        switch event.keyCode {
        case 123: delta = split.isVertical ? -10 : 0
        case 124: delta = split.isVertical ? 10 : 0
        case 125: delta = split.isVertical ? 0 : 10
        case 126: delta = split.isVertical ? 0 : -10
        default: super.keyDown(with: event); return
        }
        split.setPosition((split.isVertical ? first.frame.width : first.frame.height) + delta, ofDividerAt: 0)
    }
}
