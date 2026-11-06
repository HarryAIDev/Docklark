import AppKit
import SessionCore

@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    let workspaceID = UUID()
    lazy var commandController = WorkspaceCommandController(workspace: self)
    lazy var connectionActions = ConnectionActions(store: store, colors: colorSettings,
        canPerform: { [weak self] in self?.acceptsCommandRouting == true },
        onConnect: { [weak self] in self?.open($0) })
    var acceptsCommandRouting: Bool { !isClosed && !closeAfterExit }
    let store: CatalogStore
    let recents: RecentConnectionsStore
    let colorSettings: TerminalColorSettings
    let opacitySettings: WindowOpacitySettings
    let viewPreferences: WorkspaceViewPreferences
    let allowsConnections: Bool
    private(set) var layout = WorkspaceLayout()
    private var storage: [UUID: WorkspaceTabContent] = [:]
    private(set) var panes: [UUID: SessionPaneController] = [:]
    private var closingIDs = Set<UUID>()
    private var runningState: [UUID: String] = [:]
    private(set) var searchController: TerminalSearchController?
    private(set) var closeAfterExit = false
    private var isClosed = false
    let favoriteBar = HorizontalBar(height: 32, overlayScrolling: true, row: ShortcutStackView())
    private(set) var favoritesDockBar: WorkspaceShortcutBar!
    private(set) var shortcutDock: WorkspaceDockHost!
    private var updatingMinimumSize = false
    let layoutContainer = NSView()
    private(set) var toolPanels: WorkspaceToolPanels!
    let panelPreferences: WorkspacePanelPreferences
    private let contentController = NSViewController()
    private var layoutController: NSViewController?
    let commandToolbarHost = WorkspaceContextView()
    private(set) var commandToolbar: WorkspaceToolbarView?
    weak var commandMenus: WorkspaceMenuController?
    private var quickSwitcher: WorkspaceQuickSwitcher?
    func showQuickSwitcher() { quickSwitcher = WorkspaceQuickSwitcher(workspace: self); quickSwitcher?.present() }
    var onNewWindow: (() -> Void)?
    var onCreateDetachedWindow: (() -> SessionWindowController?)?
    var onManageConnections: (() -> Void)?
    var onManageCommands: (() -> Void)?
    var onClosed: (() -> Void)?
    var onFocused: (() -> Void)?
    var onSessionChanged: (() -> Void)?
    var restoreNamedWorkspace: ((WorkspaceSnapshot) -> Void)?
    var sessions: [SSHSession] { layout.tabs.compactMap { storage[$0]?.session } }
    var selectedTabID: UUID? { layout.pane(layout.activePane)?.selected }
    var selected: SSHSession? { selectedTabID.flatMap { storage[$0]?.session } }
    var hasRunningSession: Bool { sessions.contains { $0.isRunning } }
    var unreadCount: Int { sessions.filter { $0.activity.state.hasUnreadOutput }.count }
    var activityWindowIsForeground: (NSWindow) -> Bool = { NSApp.isActive && $0.isKeyWindow }
    var acceptsSessionMoves: Bool { !isClosed && !closeAfterExit && window?.attachedSheet == nil && NSApp.modalWindow == nil }

    init(store: CatalogStore, allowsConnections: Bool = true, recents: RecentConnectionsStore = .shared, showsStartPage: Bool = true,
         colors: TerminalColorSettings = .shared, opacity: WindowOpacitySettings = .shared,
         viewPreferences: WorkspaceViewPreferences = .shared, panelPreferences: WorkspacePanelPreferences? = nil) {
        self.store = store; self.allowsConnections = allowsConnections; self.recents = recents
        colorSettings = colors; opacitySettings = opacity
        self.viewPreferences = viewPreferences
        self.panelPreferences = panelPreferences ?? WorkspacePanelPreferences(persists: allowsConnections)
        let window = DocklarkWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.styleMask.insert(.fullSizeContentView)
        window.title = L10n.text("session_window_controller.docklark_ssh_workspace")
        window.isReleasedWhenClosed = false; window.delegate = self; window.tabbingMode = .disallowed
        contentController.view = WorkspaceBackgroundView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820))
        window.contentViewController = contentController
        buildInterface()
        if showsStartPage { insertHome() }
        rebuildLayout(); reloadCatalog(); refreshAll(); window.center()
        window.initialFirstResponder = selectedTabID.flatMap { storage[$0]?.home?.addressField }
        SessionMoveCoordinator.shared.register(self)
        opacitySettings.register(window)
        NotificationCenter.default.addObserver(self, selector: #selector(backgroundSettingsChanged),
            name: WindowOpacitySettings.changed, object: opacitySettings)
        applyBackgroundSettings()
        NotificationCenter.default.addObserver(self, selector: #selector(catalogChanged(_:)), name: CatalogStore.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(viewPreferencesChanged(_:)), name: WorkspaceViewPreferences.changed, object: viewPreferences)
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(activityVisibilityChanged(_:)), name: name, object: nil)
        }
        applyViewPreferences()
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
    func createConnection() {
        guard let edit = editConnection(store: store, colors: colorSettings) else { return }
        Task { [weak self] in
            guard let self, await store.upsert(edit), acceptsCommandRouting else { return }
            open(edit.profile)
        }
    }
    func open(_ profile: ConnectionProfile, startImmediately: Bool = true, at insertionIndex: Int? = nil) {
        guard !closeAfterExit else { return }
        do {
            if insertionIndex == nil, let current = selected,
               try current.connect(to: profile, startImmediately: startImmediately && allowsConnections) {
                if startImmediately && allowsConnections { recents.record(profile, catalog: store.value) }
                refreshAll(); focusSelected(); searchController?.workspaceChanged(); onSessionChanged?()
                return
            }
            let next = try SSHSession(profile: profile, colors: colorSettings, passwords: store.passwords,
                                      preparePasswordAccess: store.preparePasswordAccess)
            let homeID = insertionIndex == nil ? selectedTabID.flatMap { storage[$0]?.home?.id } : nil
            if let homeID {
                next.tabAppearance.colorOverride = storage[homeID]?.appearance.colorOverride
                next.isLocked = storage[homeID]?.isLocked ?? false
            }
            let index = insertionIndex ?? homeID.flatMap { layout.pane(layout.activePane)?.tabs.firstIndex(of: $0) }
            storage[next.id] = .ssh(next); bind(next)
            layout.insert(next.id, in: layout.activePane, at: index)
            if let homeID { storage.removeValue(forKey: homeID); layout.remove(homeID) }
            refreshAll(); select(next.id)
            if startImmediately && allowsConnections {
                recents.record(profile, catalog: store.value); next.start()
            }
            searchController?.workspaceChanged(); onSessionChanged?()
        } catch { message(L10n.text("session_window_controller.unable_to_open_connection"), error.localizedDescription) }
    }
    func openAuxiliary(source: SSHSession, container: RemoteContainer) throws {
        guard allowsConnections, let target = source.resourceMonitorTarget else { throw ResourceMonitorError.invalidTarget }
        var profile = source.profile; profile.name = source.displayName + " / " + container.name
        profile.host = target.host; profile.port = target.port; profile.username = target.username
        profile.authentication = .interactive; profile.identityFile = ""; profile.sshOptions = nil
        let next = try SSHSession(profile: profile, colors: colorSettings, passwords: store.passwords)
        next.terminal.temporaryPaletteID = source.terminal.temporaryPaletteID
        next.configureAuxiliary(source: source, target: target, command: try RemoteToolCommand.container(container.id, action: "shell"))
        storage[next.id] = .ssh(next); bind(next); layout.insert(next.id, in: layout.activePane)
        refreshAll(); select(next.id); next.start()
    }
    private func bind(_ session: SSHSession) {
        session.routeCatalogProvider = { [weak store] in store?.value ?? Catalog() }
        if session.workbench == nil { session.workbench = WorkbenchSessionController(session: session, store: WorkbenchStore.forCatalog(store)) }
        session.workbench?.onChanged = { [weak session] in session?.onChanged?() }
        SessionMonitoringService.shared.register(session)
        session.ownerWindow = window
        let currentProfile = store.value.connections.first(where: { $0.id == session.profile.id }) ?? session.profile
        session.terminal.configureColors(id: currentProfile.terminalPaletteID, legacy: currentProfile.terminalColorScheme)
        session.tabAppearance.connectionColor = currentProfile.tabColorRGB
        session.tabAppearance.folderColor = store.value.connectionFolderColor(for: currentProfile.group)
        session.terminal.onReconnect = { [weak self, weak session] in if let id = session?.id { self?.reconnect(id) } }
        session.terminal.onDisconnect = { [weak self, weak session] in if let id = session?.id { self?.disconnect(id) } }
        session.terminal.onFind = { [weak self, weak session] action in
            guard let self, let session, self.acceptsCommandRouting, self.session(session.id) === session else { return }
            self.activateSearchResult(session.id); self.performSearchAction(action)
        }
        session.onOutputChanged = { [weak self] in self?.searchController?.outputChanged() }
        session.activity.isViewed = { [weak self, weak session] in
            guard let self, let session else { return false }
            return self.isViewing(session.id)
        }
        session.activity.onUnreadChanged = { [weak self, weak session] in
            guard let self, let session, self.acceptsCommandRouting, self.storage[session.id]?.session === session else { return }
            self.refreshActivityIndicators()
        }
        session.activity.onTrafficChanged = { [weak self, weak session] in
            guard let self, let session, self.acceptsCommandRouting, self.storage[session.id]?.session === session else { return }
            for pane in self.panes.values where pane.state?.selected == session.id { pane.refreshTraffic() }
        }
        session.onChanged = { [weak self, weak session] in
            guard let self, let session, self.storage[session.id]?.session === session else { return }
            let presentation = "\(session.state)|\(session.tabTitle(showTerminalTitle: self.viewPreferences.shows(.terminalTitle)))|\(session.endpointLabel)"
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
        let toolbar = commandToolbarHost
        toolbar.identifier = NSUserInterfaceItemIdentifier("Docklark.ToolbarHost")
        let composer = commandController.view
        favoriteBar.scrollsVerticallyToHorizontally = true; favoriteBar.coordinatesButtonHover = true
        favoriteBar.identifier = NSUserInterfaceItemIdentifier("Docklark.FavoritesBar")
        favoriteBar.contextMenuProvider = { [weak self] in self?.viewPreferences.visibilityMenu() ?? NSMenu() }
        commandToolbarHost.contextMenuProvider = favoriteBar.contextMenuProvider
        toolbar.heightAnchor.constraint(equalToConstant: 34).isActive = true
        favoritesDockBar = WorkspaceShortcutBar(id: .favorites, list: favoriteBar, height: 32, workspace: self)
        toolPanels = WorkspaceToolPanels(workspace: self, terminal: layoutContainer); contentController.addChild(toolPanels)
        let stack = WorkspaceDockHost(favorites: favoritesDockBar, commands: commandController.quickCommandsBar,
            toolbar: toolbar, terminal: toolPanels.view, composer: composer, preferences: viewPreferences)
        shortcutDock = stack
        content.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        // Extend only the backdrop under the titlebar, never the interactive content.
        // A view's safe-area guide survives titlebar/fullscreen transitions.
        // NSWindow can replace its contentLayoutGuide when its style changes.
        let guide = content.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: guide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
        ])
    }
    func installCommandToolbar(menus: WorkspaceMenuController) {
        commandMenus = menus
        guard commandToolbar == nil else { return }
        let toolbar = WorkspaceToolbarView(menus: menus, workspace: self)
        commandToolbar = toolbar; pin(toolbar, to: commandToolbarHost)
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
                    firstMinimum: first.minimumSize(paneMinimums: paneMinimums), secondMinimum: second.minimumSize(paneMinimums: paneMinimums))
                split.onRatioChanged = { [weak self] ratio in self?.layout.setRatio(ratio, for: id) }
                return split
            }
        }
        let root = build(layout.root); layoutController = root
        contentController.addChild(root)
        pin(root.view, to: layoutContainer)
        updateMinimumSize()
        refreshAll()
    }
    func reloadCatalog() {
        if store.loadError == nil { recents.reconcile(with: store.value) }
        for session in sessions {
            if let profile = store.value.connections.first(where: { $0.id == session.profile.id }) {
                session.terminal.configureColors(id: profile.terminalPaletteID, legacy: profile.terminalColorScheme)
                session.tabAppearance.connectionColor = profile.tabColorRGB
                session.tabAppearance.folderColor = store.value.connectionFolderColor(for: profile.group)
                session.workbench?.connectionSettings = profile.workbench; session.workbench?.settingsChanged()
            }
        }
        storage.values.compactMap(\.home).forEach { $0.reload() }
        let favorites: [NSView] = store.value.orderedFavorites.map { profile in
            let id = profile.id
            let button = ActionButton(profile.name) { [weak self] in self?.connectionActions.connect([id]) }
            button.identifier = NSUserInterfaceItemIdentifier("Docklark.Favorite." + id.uuidString)
            button.shortcutID = id; button.refusesFirstResponder = true
            button.trackDrag = { [weak self, weak button] event, click in
                guard let self, let button else { return }
                WorkspaceShortcutDrag(workspace: self, payload: .favorite(id)).track(event, button: button, click: click)
            }
            button.hoverFeedback.enabled = true
            button.contextMenuProvider = { [weak self] in self?.connectionActions.menu(for: [id]) ?? NSMenu() }
            button.toolTip = L10n.text("session_window_controller.favorite_connection_tooltip", profile.name,
                "\(profile.username)@\(profile.host):\(profile.port)", ConnectionFolder.displayPath(profile.group)) + "\n" + L10n.text("shortcut_drag.favorite_hint")
            return button
        }
        favoriteBar.replace([label(L10n.text("common.favorites_2"), small: true)] + (favorites.isEmpty ? [label(L10n.text("session_window_controller.add_favorites_in_connection_manager"), small: true)] : favorites))
        commandController.reloadCatalog()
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
        let alert = NSAlert(); alert.messageText = L10n.text("common.tab_color"); alert.informativeText = L10n.text("session_window_controller.choose_a_color_or_enter_rrggbb_applies_to_this")
        editor.frame = NSRect(x: 0, y: 0, width: 180, height: 30); alert.accessoryView = editor
        alert.addButton(withTitle: L10n.text("common.ok")); alert.addButton(withTitle: L10n.text("common.cancel"))
        while alert.runModal() == .alertFirstButtonReturn {
            if let rgb = editor.rgb { setTabColor(rgb, for: tabID); return }
            message(L10n.text("common.invalid_color_format"), L10n.text("session_window_controller.enter_a_six_digit_hexadecimal_color_such_as_d9d9d9"))
        }
    }
    func activatePane(_ id: UUID) { layout.activate(id); toolPanels?.refreshSession(); onFocused?(); refreshStatus(); searchController?.workspaceChanged() }
    func select(_ id: UUID, focusTerminal: Bool = true) {
        guard storage[id] != nil else { return }
        let changed = selectedTabID != id
        layout.select(id); onFocused?(); refreshAll()
        if let paneID = layout.containing(id)?.id { panes[paneID]?.revealSelectedTab() }
        if focusTerminal { focusSelected() }
        if changed { searchController?.workspaceChanged() }
    }
    private func refreshAll() {
        for entry in storage.values {
            let profile = entry.session.map { session in store.value.connections.first(where: { $0.id == session.profile.id }) ?? session.profile }
                ?? entry.home?.restoredProfileID.flatMap { id in store.value.connections.first { $0.id == id } }
            entry.appearance.connectionColor = profile?.tabColorRGB
            entry.appearance.folderColor = profile.flatMap { store.value.connectionFolderColor(for: $0.group) }
        }
        toolPanels?.refreshSession()
        panes.values.forEach { $0.refresh() }
        applyBackgroundSettings()
        refreshStatus(); markVisibleSessionsRead()
    }
    @objc private func backgroundSettingsChanged() { applyBackgroundSettings() }
    func applyBackgroundSettings() {
        let alpha = opacitySettings.backgroundOpacity
        (contentController.view as? WorkspaceBackgroundView)?.apply(opacitySettings)
        favoritesDockBar?.backgroundOpacity = alpha
        commandController.quickCommandsBar.backgroundOpacity = alpha
        commandToolbarHost.backgroundOpacity = alpha
        commandController.view.backgroundOpacity = alpha
        for session in sessions { session.terminal.applyBackgroundOpacity(alpha) }
        for pane in panes.values { pane.applyBackgroundOpacity(alpha) }
    }
    private func refreshStatus() {
        updateMinimumSize()
        panes.values.forEach { $0.refreshStatus() }
        commandToolbar?.refresh()
        updateWindowTitle()
        NotificationCenter.default.post(name: WorkspaceCommandController.recipientsChanged, object: self)
    }
    func isViewing(_ id: UUID) -> Bool {
        guard acceptsCommandRouting, let window, window.isVisible, !window.isMiniaturized, activityWindowIsForeground(window),
              let pane = layout.containing(id), pane.selected == id, let controller = panes[pane.id] else { return false }
        let container = controller.terminalContainer
        return container.window === window && !container.isHiddenOrHasHiddenAncestor && !container.visibleRect.isEmpty
    }
    func markVisibleSessionsRead() {
        for session in sessions where isViewing(session.id) { session.activity.markRead() }
    }
    private func refreshActivityIndicators() {
        for pane in panes.values { pane.refreshActivityIndicators() }
        updateWindowTitle()
    }
    private func updateWindowTitle() {
        let base = selected.map { "\($0.displayName) · Docklark" } ?? L10n.text("session_window_controller.docklark_ssh_workspace")
        let count = unreadCount
        let title = base + (count > 0 ? " " + L10n.plural("activity.window_updates", count: count) : "")
        if window?.title != title { window?.title = title }
    }
    @objc private func activityVisibilityChanged(_ note: Notification) { markVisibleSessionsRead() }
    func showSearch(presentation: TerminalSearchPresentation = .inline) {
        guard acceptsCommandRouting, !sessions.isEmpty, presentation != .inline || selected != nil else { return }
        if searchController == nil { searchController = TerminalSearchController(workspace: self) }
        searchController?.present(prefill: selected?.terminal.getSelection(), presentation: presentation)
    }
    func performSearchAction(_ action: TerminalSearchAction) {
        switch action {
        case .present(let presentation): showSearch(presentation: presentation)
        case .close: searchController?.dismiss()
        case .useSelection:
            showSearch(); searchController?.useSelection(selected?.terminal.getSelection())
        case .next, .previous:
            if searchController == nil { showSearch() }
            if case .previous = action { searchController?.navigate(backward: true) }
            else { searchController?.navigate(backward: false) }
        }
    }
    func activateSearchResult(_ id: UUID) { select(id, focusTerminal: false) }
    func disconnectSelected() { if let id = selected?.id { disconnect(id) } }
    func disconnect(_ id: UUID) {
        guard let s = storage[id]?.session, s.canDisconnect,
              confirm(L10n.text("session_window_controller.disconnect", "\(s.displayName)"), L10n.text("session_window_controller.only_this_tab_will_disconnect_temporary_files_from_active"), accept: L10n.text("session_window_controller.disconnect_2")) else { return }
        s.disconnect(); refreshStatus()
    }
    func reconnectSelected() { if let id = selected?.id { reconnect(id) } }
    func reconnect(_ id: UUID) {
        guard let session = storage[id]?.session, !session.isClosing, allowsConnections else { return }
        if session.isRunning {
            guard confirm(L10n.text("session_window_controller.reconnect", session.reconnectTargetLabel), L10n.text("session_window_controller.the_current_terminal_process_will_end_and_this_tab"), accept: L10n.text("common.reconnect")) else { return }
        }
        session.reconnect(); refreshAll()
    }
    func renameSelected() {
        if let id = selectedTabID { renameTab(id) }
    }
    func renameTab(_ id: UUID) {
        guard let s = session(id) else { return }
        let input = NSTextField(string: s.displayName); input.frame.size = NSSize(width: 320, height: 24)
        let alert = NSAlert(); alert.messageText = L10n.text("session_window_controller.rename_tab"); alert.informativeText = L10n.text("session_window_controller.renaming_changes_only_the_tab_title_it_does_not"); alert.accessoryView = input
        alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, name.utf8.count <= 256, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                s.displayName = name; refreshAll()
            }
        }
    }
    func closeSelected() { if let id = selectedTabID { closeTab(id) } else { window?.performClose(nil) } }
    func closeTab(_ id: UUID, confirmRunning: Bool = true) {
        guard let entry = storage[id], !entry.isLocked else { return }
        guard let s = entry.session else { removeSession(id); return }
        if s.isRunning {
            if confirmRunning, !confirm(L10n.text("session_window_controller.close_and_disconnect", "\(s.displayName)"), L10n.text("session_window_controller.this_tab_s_connection_and_transfers_will_end_other"), accept: L10n.text("common.close")) { return }
            closingIDs.insert(id); s.close()
        } else { s.close() }
    }
    private func removeSession(_ id: UUID) {
        searchController?.sessionWillLeave(id)
        let entry = storage.removeValue(forKey: id)
        if let terminal = entry?.session?.terminal { terminal.clearSearchHighlights(); terminal.colorSettings.unregister(terminal) }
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
    func selectWindowRelative(_ delta: Int) {
        guard acceptsSessionMoves else { return }
        let ids = layout.tabs.filter { id in
            guard let entry = storage[id], !closingIDs.contains(id) else { return false }
            return entry.session?.state != .closing && entry.session?.state != .closed
        }
        guard ids.count > 1, delta % ids.count != 0 else { return }
        let focused = (window?.firstResponder as? DocklarkTerminalView).flatMap { terminal in
            sessions.first { $0.terminal === terminal && layout.containing($0.id)?.selected == $0.id }?.id
        }
        let current = focused ?? selectedTabID
        let index = current.flatMap { ids.firstIndex(of: $0) } ?? (delta > 0 ? ids.count - 1 : 0)
        let next = (index + delta % ids.count + ids.count) % ids.count
        commandController.preserveDraftForTabNavigation()
        select(ids[next])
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
                old.activity.isViewed = { false }; old.activity.onUnreadChanged = nil; old.activity.onTrafficChanged = nil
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
    func windowDidBecomeKey(_ notification: Notification) {
        onFocused?(); CommandTargetHighlights.activate(commandController); markVisibleSessionsRead(); commandToolbar?.refresh()
    }
    func windowDidResignKey(_ notification: Notification) { commandToolbar?.refresh() }
    func windowDidDeminiaturize(_ notification: Notification) { markVisibleSessionsRead() }
    func windowDidChangeOcclusionState(_ notification: Notification) { markVisibleSessionsRead() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasRunningSession else { return true }
        if closeAfterExit { return false }
        guard confirm(L10n.text("session_window_controller.close_all_connections_in_this_window"), L10n.plural("session_window_controller.this_window_s_tabs_will_close_other_windows_are", count: sessions.count), accept: L10n.text("session_window_controller.disconnect_close")) else { return false }
        closeAfterExit = true; stopSession(); return false
    }
    func windowWillClose(_ notification: Notification) {
        toolPanels?.closePanels()
        (window?.contentView as? WorkspaceBackgroundView)?.stopBackdropBlur()
        if let window { opacitySettings.unregister(window) }
        sessions.forEach { $0.terminal.colorSettings.unregister($0.terminal) }
        commandToolbar?.stop(); isClosed = true; commandController.stop(); searchController?.shutdown(); stopSession(); SessionMoveCoordinator.shared.unregister(self); onClosed?()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func viewPreferencesChanged(_ note: Notification) { applyViewPreferences() }
    func applyViewPreferences() {
        let hidesFocusedComposer = !viewPreferences.isVisible(.composer) && window?.firstResponder === commandController.composer
        commandToolbarHost.isHidden = !viewPreferences.isVisible(.toolbar)
        commandController.applyVisibility()
        shortcutDock?.apply()
        panes.values.forEach { $0.applyVisibility() }
        updateMinimumSize(); refreshAll()
        if hidesFocusedComposer { focusSelected() }
    }
    func updateMinimumSize() {
        guard !updatingMinimumSize else { return }
        updatingMinimumSize = true; defer { updatingMinimumSize = false }
        panes.values.forEach { $0.updateTerminalMinimum() }
        let minimums = paneMinimums
        let minimum = layout.root.minimumSize(paneMinimums: minimums)
        let dockMinimum = shortcutDock?.minimumSize(terminal: NSSize(width: minimum.width, height: minimum.height),
            composerHeight: commandController.preferredHeight) ?? NSSize(width: minimum.width, height: minimum.height)
        let insets = window?.contentView?.safeAreaInsets ?? NSEdgeInsets()
        let size = NSSize(width: ceil(dockMinimum.width + insets.left + insets.right),
                          height: ceil(dockMinimum.height + insets.top + insets.bottom))
        if let window, window.contentMinSize != size {
            window.contentMinSize = size
            if let current = window.contentView?.bounds.size, current.width < size.width || current.height < size.height {
                window.setContentSize(NSSize(width: max(current.width, size.width), height: max(current.height, size.height)))
            }
        }
        func update(_ node: WorkspaceNode, controller: NSViewController?) {
            guard case .split(_, _, _, let first, let second) = node,
                  let split = controller as? WorkspaceSplitController, split.splitViewItems.count == 2 else { return }
            split.updateMinimums(first: first.minimumSize(paneMinimums: minimums), second: second.minimumSize(paneMinimums: minimums))
            update(first, controller: split.splitViewItems[0].viewController)
            update(second, controller: split.splitViewItems[1].viewController)
        }
        update(layout.root, controller: layoutController)
    }
    func minimumPaneSize(for tab: WorkspaceTabContent?) -> (width: Double, height: Double) {
        let terminal = WorkspaceTerminalSizing.minimum(for: tab?.session?.terminal)
        let rows = (viewPreferences.isVisible(.tabs) ? 30.0 : 0) + 3 + (viewPreferences.isVisible(.monitor) ? 38.0 : 0)
        return (Double(terminal.width), Double(terminal.height) + rows)
    }
    var paneMinimums: [UUID: (width: Double, height: Double)] {
        Dictionary(uniqueKeysWithValues: layout.panes.map { ($0.id, minimumPaneSize(for: $0.selected.flatMap { storage[$0] })) })
    }
    func focusComposer() {
        viewPreferences.setVisible(.composer, true); window?.makeFirstResponder(commandController.composer)
    }
    func addHomeTab(nextTo id: UUID) {
        guard let group = layout.containing(id), acceptsSessionMoves else { return }
        let home = QuickStartController(workspace: self)
        storage[home.id] = .home(home)
        layout.insert(home.id, in: group.id, at: group.tabs.firstIndex(of: id).map { $0 + 1 })
        refreshAll(); focusSelected(); searchController?.workspaceChanged()
    }
    @discardableResult
    func duplicateTab(_ id: UUID) -> UUID? {
        guard canMove(id), let entry = storage[id], let group = layout.containing(id) else { return nil }
        let copy: WorkspaceTabContent
        do {
            if let session = entry.session { copy = .ssh(try session.makeDuplicate()) }
            else {
                let home = QuickStartController(workspace: self)
                home.tabAppearance.colorOverride = entry.appearance.colorOverride; copy = .home(home)
            }
        } catch { message(L10n.text("session_window_controller.unable_to_open_connection"), error.localizedDescription); return nil }
        storage[copy.id] = copy
        if let session = copy.session { bind(session) }
        copy.appearance.connectionColor = entry.appearance.connectionColor
        layout.insert(copy.id, in: group.id, at: group.tabs.firstIndex(of: id).map { $0 + 1 })
        refreshAll(); focusSelected(); searchController?.workspaceChanged(); onSessionChanged?()
        if allowsConnections, let session = copy.session {
            if entry.session?.state == .local || entry.session?.state == .localFailed { session.startLocalShell() }
            else { session.start() }
        }
        return copy.id
    }
    func toggleTabLock(_ id: UUID) {
        guard let entry = storage[id] else { return }; entry.setLocked(!entry.isLocked); refreshAll()
    }
    func canCloseTab(_ id: UUID) -> Bool { storage[id] != nil && storage[id]?.isLocked == false && !closingIDs.contains(id) }
    func closeTabs(_ ids: [UUID]) {
        let eligible = ids.filter { canCloseTab($0) }
        guard !eligible.isEmpty else { return }
        let running = eligible.compactMap { session($0) }.filter(\.isRunning)
        if !running.isEmpty, !confirm(L10n.text("workspace.close_many"),
            running.map(\.displayName).joined(separator: "\n") + "\n\n" + L10n.text("workspace.close_many_detail"), accept: L10n.text("common.close")) { return }
        eligible.forEach { closeTab($0, confirmRunning: false) }
    }
    func canArrange(_ arrangement: WorkspaceArrangement) -> Bool {
        guard acceptsSessionMoves else { return false }
        var next = layout
        return next.arrange(arrangement, width: layoutContainer.bounds.width, height: layoutContainer.bounds.height, paneMinimums: paneMinimums)
    }
    func arrange(_ arrangement: WorkspaceArrangement) {
        guard acceptsSessionMoves else { return }
        var next = layout
        guard next.arrange(arrangement, width: layoutContainer.bounds.width, height: layoutContainer.bounds.height, paneMinimums: paneMinimums) else { return }
        applyMovedLayout(next); focusSelected()
    }
    func sortTabs(in paneID: UUID, byHost: Bool) {
        guard let pane = layout.pane(paneID) else { return }
        func key(_ id: UUID) -> String {
            guard let session = session(id) else { return "" }
            return byHost ? (session.state == .local ? "" : session.lastManualInvocation?.resolvedHost ?? session.profile.host) :
                session.tabTitle(showTerminalTitle: viewPreferences.shows(.terminalTitle))
        }
        let ordered = pane.tabs.enumerated().sorted { a, b in
            let x = key(a.element), y = key(b.element)
            if x.isEmpty != y.isEmpty { return !x.isEmpty }
            let result = x.localizedStandardCompare(y)
            return result == .orderedSame ? a.offset < b.offset : result == .orderedAscending
        }.map(\.element)
        guard layout.reorder(ordered, in: paneID) else { return }; refreshAll()
    }
    func snapshot() -> WorkspaceWindowSnapshot {
        let entries = layout.tabs.compactMap { id -> WorkspaceTabSnapshot? in
            guard let entry = storage[id] else { return nil }
            let profileID = entry.session?.profile.id ?? entry.home?.restoredProfileID
            return WorkspaceTabSnapshot(id: id, profileID: profileID,
                name: entry.session?.displayName ?? entry.home?.restoredName ?? "", color: entry.appearance.colorOverride, locked: entry.isLocked)
        }
        let frame = window?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 820)
        var snapshot = WorkspaceWindowSnapshot(root: layout.root, activePane: layout.activePane, tabs: entries,
            frame: [frame.minX, frame.minY, frame.width, frame.height], inspectorWidth: panelPreferences.inspectorWidth,
            filesHeight: panelPreferences.filesHeight, presentation: panelPreferences.preset.rawValue)
        snapshot.sidebarVisible = toolPanels.savedPanelVisibility.sidebar; snapshot.resourcesVisible = toolPanels.savedPanelVisibility.resources; snapshot.filesVisible = toolPanels.savedPanelVisibility.files
        snapshot.assistantVisible = toolPanels.savedPanelVisibility.assistant; snapshot.assistantWidth = Double(panelPreferences.assistantWidth)
        return snapshot
    }
    func restore(_ snapshot: WorkspaceWindowSnapshot) throws {
        try snapshot.validate()
        guard !hasRunningSession else { throw ConfigurationError("请在新窗口恢复工作区 / Restore into a new window") }
        storage = [:]; panes = [:]
        var mapping: [UUID: UUID] = [:]
        for entry in snapshot.tabs {
            let home = QuickStartController(workspace: self)
            home.restoredProfileID = entry.profileID; home.restoredName = entry.name
            home.tabAppearance.colorOverride = entry.color; home.isLocked = entry.locked; home.reload()
            storage[home.id] = .home(home); mapping[entry.id] = home.id
        }
        func restoreNode(_ node: WorkspaceNode) -> WorkspaceNode {
            switch node {
            case .pane(let pane): return .pane(WorkspacePane(id: pane.id, tabs: pane.tabs.compactMap { mapping[$0] }, selected: pane.selected.flatMap { mapping[$0] }))
            case .split(let id, let horizontal, let ratio, let first, let second):
                return .split(id: id, horizontal: horizontal, ratio: ratio, first: restoreNode(first), second: restoreNode(second))
            }
        }
        layout = try WorkspaceLayout(restoring: restoreNode(snapshot.root), activePane: snapshot.activePane)
        panelPreferences.inspectorWidth = snapshot.inspectorWidth; panelPreferences.filesHeight = snapshot.filesHeight
        toolPanels.applyPreset(WorkspacePresentationPreset(rawValue: snapshot.presentation) ?? .terminal)
        if let width = snapshot.assistantWidth, width.isFinite { panelPreferences.assistantWidth = CGFloat(width) }
        toolPanels.restorePanelVisibility(sidebar: snapshot.sidebarVisible, resources: snapshot.resourcesVisible, files: snapshot.filesVisible, assistant: snapshot.assistantVisible)
        rebuildLayout()
        if let screen = NSScreen.screens.max(by: { a, b in
            let frame = NSRect(x: snapshot.frame[0], y: snapshot.frame[1], width: snapshot.frame[2], height: snapshot.frame[3])
            return a.visibleFrame.intersection(frame).width < b.visibleFrame.intersection(frame).width
        }) {
            let visible = screen.visibleFrame
            let width = min(visible.width, max(window?.minSize.width ?? 420, snapshot.frame[2]))
            let height = min(visible.height, max(window?.minSize.height ?? 340, snapshot.frame[3]))
            window?.setFrame(NSRect(x: min(max(visible.minX, snapshot.frame[0]), visible.maxX - width),
                y: min(max(visible.minY, snapshot.frame[1]), visible.maxY - height), width: width, height: height), display: true)
        }
        focusSelected()
    }
}
