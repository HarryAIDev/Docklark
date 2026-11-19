import AppKit
import SessionCore

@MainActor
final class SessionPaneView: NSView {
    weak var controller: SessionPaneController?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); controller?.refreshMonitoring() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); controller?.updateAccent() }
    override func layout() { super.layout(); controller?.layoutNavigation() }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { controller?.updateCompactNavigation(); needsLayout = true }
    }
}

@MainActor
final class SessionPaneController: NSViewController {
    let id: UUID
    weak var workspace: SessionWindowController?
    let tabBar = HorizontalBar(height: 30, overlayScrolling: true, row: SessionTabRow())
    let tabStrip = WorkspaceBackgroundSurface()
    let scrollLeftButton = TabNavigationButton(frame: .zero)
    let scrollRightButton = TabNavigationButton(frame: .zero)
    let tabListButton = TabNavigationButton(frame: .zero)
    let statusAccessory = SessionStatusAccessoryView(frame: .zero)
    private var tabToReveal: UUID?
    private var lastTabViewportWidth: CGFloat = 0
    private(set) var tabButtons: [SessionTabButton] = []
    private var shownID: UUID?
    let terminalContainer = TerminalBackgroundView(frame: .zero)
    let searchOverlay = TerminalSearchOverlayView()
    let commandTargetBorder = CommandTargetBorderView(frame: .zero)
    let accentStrip = NSView()
    let monitorBar = ResourceMonitorBar()
    private let monitorHost = WorkspaceBackgroundSurface()
    private(set) var monitorOverflow: HorizontalOverflowView!
    private var terminalMinimumHeight: NSLayoutConstraint!
    private let emptyMonitor = ResourceMonitor()
    var resourceMonitor: ResourceMonitor { selected.map { SessionMonitoringService.shared.monitor(for: $0) } ?? emptyMonitor }
    var state: WorkspacePane? { workspace?.layout.pane(id) }
    var selected: SSHSession? { state?.selected.flatMap { workspace?.session($0) } }
    // Compatibility accessors, not per-pane views: every pane returns the SAME window composer.
    let composer: CommandComposerView
    func sendComposer() { workspace?.commandController.sendComposer() }
    func reloadCatalog() { workspace?.commandController.reloadCatalog() }

    init(id: UUID, workspace: SessionWindowController) {
        self.id = id; self.workspace = workspace; composer = workspace.commandController.composer
        super.init(nibName: nil, bundle: nil)
        let root = SessionPaneView(frame: NSRect(x: 0, y: 0, width: 420, height: 340)); root.controller = self; view = root
        buildInterface()
        NotificationCenter.default.addObserver(self, selector: #selector(sharedMonitorChanged(_:)), name: SessionMonitoringService.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(codexControlChanged(_:)), name: SSHSession.codexControlChanged, object: nil)
        monitorBar.onPreferencesChanged = { [weak self] in self?.refreshMonitoring() }
        monitorBar.onRefresh = { [weak self] in self?.resourceMonitor.refreshNow() }
        for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(monitorVisibilityChanged), name: name, object: nil)
        }
    }
    required init?(coder: NSCoder) { fatalError("Use init(id:workspace:)") }
    private func buildInterface() {
        tabBar.scrollsVerticallyToHorizontally = true; tabBar.coordinatesButtonHover = true
        tabBar.row.alignment = .bottom
        tabBar.row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 0, right: 6)
        let navigation = NSStackView(); navigation.spacing = 0; navigation.alignment = .centerY
        for (button, symbol, key, identifier) in [
            (scrollLeftButton, "chevron.left", "activity.scroll_left", "Docklark.Tabs.ScrollLeft"),
            (scrollRightButton, "chevron.right", "activity.scroll_right", "Docklark.Tabs.ScrollRight"),
            (tabListButton, "chevron.down", "activity.pane_tabs", "Docklark.Tabs.List")
        ] {
            button.title = ""; button.bezelStyle = .smallSquare; button.isBordered = false; button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: L10n.text(key))
            button.toolTip = L10n.text(key); button.setAccessibilityLabel(L10n.text(key))
            button.identifier = NSUserInterfaceItemIdentifier(identifier)
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
            navigation.addArrangedSubview(button)
        }
        scrollLeftButton.handler = { [weak self] in self?.scrollTabs(direction: -1) }
        scrollRightButton.handler = { [weak self] in self?.scrollTabs(direction: 1) }
        tabListButton.handler = { [weak self] in
            guard let self, let workspace = self.workspace else { return }
            WorkspaceSessionMenu.make(workspace: workspace, scope: .pane(self.id))
                .popUp(positioning: nil, at: NSPoint(x: 0, y: self.tabListButton.bounds.minY), in: self.tabListButton)
        }
        tabBar.onViewportChanged = { [weak self] in self?.tabViewportChanged() }
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        navigation.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.addSubview(tabBar); tabStrip.addSubview(navigation)
        NSLayoutConstraint.activate([
            tabStrip.heightAnchor.constraint(equalToConstant: 30),
            tabBar.leadingAnchor.constraint(equalTo: tabStrip.leadingAnchor), tabBar.topAnchor.constraint(equalTo: tabStrip.topAnchor),
            tabBar.trailingAnchor.constraint(equalTo: navigation.leadingAnchor, constant: -4),
            navigation.trailingAnchor.constraint(equalTo: tabStrip.trailingAnchor, constant: -6),
            navigation.centerYAnchor.constraint(equalTo: tabStrip.centerYAnchor)
        ])
        accentStrip.wantsLayer = true
        accentStrip.identifier = NSUserInterfaceItemIdentifier("Docklark.TabAccent")
        monitorBar.scrollsAllMetrics = false
        monitorOverflow = HorizontalOverflowView(content: monitorBar, height: 30, minimumWidth: 520)
        monitorHost.addSubview(monitorOverflow)
        statusAccessory.translatesAutoresizingMaskIntoConstraints = false; monitorHost.addSubview(statusAccessory)
        statusAccessory.menuProvider = { [weak self] in
            guard let self, let workspace = self.workspace else { return NSMenu() }
            return WorkspaceSessionMenu.make(workspace: workspace, scope: .window)
        }
        monitorBar.onContentWidthChanged = { [weak self] in
            guard let self else { return }; self.monitorOverflow.minimumContentWidth = 520
        }
        let stack = NSStackView(views: [tabStrip, accentStrip, terminalContainer, monitorHost])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 0; stack.detachesHiddenViews = true
        stack.distribution = .fill
        for child in [tabStrip, accentStrip, terminalContainer, monitorHost] {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        terminalContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        terminalMinimumHeight = terminalContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: WorkspaceTerminalSizing.minimum(for: selected?.terminal).height)
        NSLayoutConstraint.activate([
            accentStrip.heightAnchor.constraint(equalToConstant: 3),
            terminalMinimumHeight,
            monitorHost.heightAnchor.constraint(equalToConstant: 38),
            monitorOverflow.leadingAnchor.constraint(equalTo: monitorHost.leadingAnchor, constant: 8),
            monitorOverflow.trailingAnchor.constraint(equalTo: statusAccessory.leadingAnchor, constant: -6),
            monitorOverflow.topAnchor.constraint(equalTo: monitorHost.topAnchor, constant: 3),
            statusAccessory.trailingAnchor.constraint(equalTo: monitorHost.trailingAnchor, constant: -8),
            statusAccessory.centerYAnchor.constraint(equalTo: monitorOverflow.centerYAnchor),
            statusAccessory.heightAnchor.constraint(equalToConstant: 30)
        ])
        pin(stack, to: view)
        searchOverlay.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(searchOverlay)
        NSLayoutConstraint.activate([
            searchOverlay.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
            searchOverlay.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),
            searchOverlay.topAnchor.constraint(equalTo: terminalContainer.topAnchor),
            searchOverlay.bottomAnchor.constraint(equalTo: terminalContainer.bottomAnchor)
        ])
        applyVisibility()
    }
    func updateTerminalMinimum() {
        let height = WorkspaceTerminalSizing.minimum(for: selected?.terminal).height
        if terminalMinimumHeight.constant != height { terminalMinimumHeight.constant = height }
    }
    func applyVisibility() {
        guard let preferences = workspace?.viewPreferences else { return }
        tabBar.isHidden = !preferences.isVisible(.tabs)
        tabStrip.isHidden = tabBar.isHidden
        monitorHost.isHidden = !preferences.isVisible(.monitor)
        refreshMonitoring()
    }
    func updateAccent() {
        let tab = state?.selected.flatMap { workspace?.tab($0) }
        let rgb = tab.map { $0.appearance.color ?? WorkspaceTabAppearance.defaultRGB }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            accentStrip.layer?.backgroundColor = (rgb.map(SearchColorSettings.color) ?? .separatorColor).cgColor
        }
    }
    func refresh() {
        guard let state else { return }
        let reveal = shownID != state.selected || tabButtons.isEmpty
        if shownID != state.selected || terminalContainer.subviews.isEmpty {
            shownID = state.selected
            terminalContainer.subviews.forEach { $0.removeFromSuperview() }
            if let selected {
                selected.view.frame = terminalContainer.bounds; selected.view.autoresizingMask = [.width, .height]
                terminalContainer.addSubview(selected.view)
            } else if let tabID = state.selected, let home = workspace?.tab(tabID)?.home {
                home.view.frame = terminalContainer.bounds; home.view.autoresizingMask = [.width, .height]
                terminalContainer.addSubview(home.view)
            }
        }
        var items: [NSView] = []; tabButtons = []
        for (index, tabID) in state.tabs.enumerated() {
            guard let tab = workspace?.tab(tabID) else { continue }
            let button = SessionTabButton(tab: tab, index: index, selected: tabID == state.selected, pane: self)
            tabButtons.append(button); items.append(button)
        }
        let add = ActionButton("＋") { [weak self] in
            guard let self else { return }; self.workspace?.activatePane(self.id); self.workspace?.addHomeTab()
        }
        add.hoverFeedback.enabled = true
        add.toolTip = L10n.text("workspace_menu_definition.new_tab_quick_connect")
        add.setAccessibilityLabel(add.toolTip)
        add.identifier = NSUserInterfaceItemIdentifier("Docklark.AddTab")
        let addHost = NSView(); addHost.translatesAutoresizingMaskIntoConstraints = false
        add.translatesAutoresizingMaskIntoConstraints = false; addHost.addSubview(add)
        NSLayoutConstraint.activate([
            add.leadingAnchor.constraint(equalTo: addHost.leadingAnchor), add.trailingAnchor.constraint(equalTo: addHost.trailingAnchor),
            add.bottomAnchor.constraint(equalTo: addHost.bottomAnchor, constant: -3),
            add.topAnchor.constraint(equalTo: addHost.topAnchor)
        ])
        items.append(addHost)
        tabBar.replace(items); refreshStatus()
        updateCommandTargets()
        if reveal { revealSelectedTab() }
    }
    func revealSelectedTab() { tabToReveal = state?.selected; view.needsLayout = true }
    func updateCompactNavigation() { statusAccessory.setCompact(view.bounds.width < 320) }
    func layoutNavigation() {
        updateCompactNavigation()
        if let id = tabToReveal, let button = tabButtons.first(where: { $0.sessionID == id }), tabBar.contentView.bounds.width > 0 {
            tabBar.row.layoutSubtreeIfNeeded()
            if button.bounds.width > 0 {
                tabToReveal = nil
                let viewport = tabBar.contentView.bounds, rect = button.frame.insetBy(dx: -6, dy: 0)
                let x: CGFloat
                if rect.width > viewport.width || rect.minX < viewport.minX { x = rect.minX }
                else if rect.maxX > viewport.maxX { x = rect.maxX - viewport.width }
                else { x = viewport.minX }
                tabBar.scrollHorizontally(by: x - viewport.minX)
            }
        }
        updateTabNavigation()
    }
    private func scrollTabs(direction: CGFloat) { tabBar.scrollHorizontally(by: direction * max(1, tabBar.contentView.bounds.width * 0.8)) }
    private func tabViewportChanged() {
        let width = tabBar.contentView.bounds.width
        if width > 0, abs(width - lastTabViewportWidth) > 0.5 {
            lastTabViewportWidth = width; revealSelectedTab()
        }
        updateTabNavigation()
    }
    private func updateTabNavigation() {
        let viewport = tabBar.contentView.bounds
        let left = viewport.minX > 0.5
        let right = viewport.maxX < tabBar.row.bounds.maxX - 0.5
        if scrollLeftButton.isEnabled != left { scrollLeftButton.isEnabled = left }
        if scrollRightButton.isEnabled != right { scrollRightButton.isEnabled = right }
    }
    func refreshActivityIndicators() {
        tabButtons.forEach { $0.updateUnreadIndicator() }
        statusAccessory.updateCount(workspace?.layout.tabs.count ?? 0, unread: workspace?.unreadCount ?? 0)
    }
    @objc private func codexControlChanged(_ notification: Notification) {
        guard let session = notification.object as? SSHSession else { return }
        tabButtons.first { $0.sessionID == session.id }?.updateCodexControl()
    }
    func updateCommandTargets() {
        tabButtons.forEach { $0.updateCommandTarget(CommandTargetHighlights.presentation(for: $0.sessionID)) }
        commandTargetBorder.highlight = state?.selected.map { CommandTargetHighlights.presentation(for: $0) } ?? CommandTargetHighlight()
        if commandTargetBorder.superview == nil {
            commandTargetBorder.frame = terminalContainer.bounds; commandTargetBorder.autoresizingMask = [.width, .height]
            terminalContainer.addSubview(commandTargetBorder, positioned: .above, relativeTo: nil)
        }
        commandTargetBorder.toolTip = commandTargetBorder.highlight.description
    }
    func refreshTraffic() { statusAccessory.updateTraffic(selected?.activity.traffic ?? .init()) }
    func applyBackgroundOpacity(_ alpha: CGFloat) {
        tabStrip.backgroundOpacity = alpha
        monitorHost.backgroundOpacity = alpha
        terminalContainer.backgroundOpacity = alpha
        // The terminal renders its own default background, including OSC changes.
        // Only the home/empty pane needs a container background.
        terminalContainer.showsBackground = selected == nil
    }
    func refreshStatus() {
        let runtime = selected?.workbench
        monitorBar.updateTranscript(active: runtime?.logActive == true, paused: runtime?.logPaused == true, visible: selected?.state == .connected) { [weak self] in
            guard let self, let session = selected, let workspace else { return }
            let ticket = session.inputGeneration, menu = NSMenu()
            menu.addItem(ActionMenuItem(toolText("开始／恢复记录", "Start / resume transcript")) { [weak session] in if session?.inputGeneration == ticket { session?.workbench?.startLogging() } })
            menu.addItem(ActionMenuItem(toolText("暂停记录", "Pause transcript")) { [weak session] in if session?.inputGeneration == ticket { session?.workbench?.pauseLogging() } })
            menu.addItem(ActionMenuItem(toolText("停止记录", "Stop transcript")) { [weak session] in if session?.inputGeneration == ticket { session?.workbench?.stopLogging() } })
            menu.addItem(ActionMenuItem(toolText("查看日志与规则…", "View logs & rules…")) { [weak workspace] in if let workspace { WorkbenchSettingsController.show(workspace: workspace) } })
            menu.popUp(positioning: nil, at: .zero, in: monitorBar.transcriptButton)
        }
        refreshMonitoring()
        updateAccent()
        terminalContainer.showsBackground = selected == nil
        let session = selected
        let size = session?.terminal.terminalDimensions
        var status = session?.statusText ?? L10n.text("common.not_connected")
        if let directory = session?.shellIntegration.directory { status += " · " + directory.path }
        if let code = session?.shellIntegration.exitStatus { status += " · " + L10n.text("terminal_improvements.exit_status", String(code)) }
        monitorBar.updateConnection(endpoint: session?.monitoringEndpointLabel, status: status,
            state: session?.state ?? .idle, dimensions: size.map { "\($0.cols)×\($0.rows)" })
        monitorBar.updateSessionStatus(session?.statusPresentation ?? .init())
        refreshTraffic(); refreshActivityIndicators()
    }
    override func viewDidAppear() { super.viewDidAppear(); refreshMonitoring(); workspace?.markVisibleSessionsRead() }
    @objc private func sharedMonitorChanged(_ note: Notification) {
        guard monitoringVisible, let selected,
              note.userInfo?["sessionID"] as? UUID == selected.id else { return }
        monitorBar.update(SessionMonitoringService.shared.presentation(for: selected), endpoint: selected.monitoringEndpointLabel)
    }
    private var monitoringVisible: Bool {
        view.window?.isVisible == true && view.window?.isMiniaturized == false &&
            !view.isHiddenOrHasHiddenAncestor && !monitorHost.isHidden && !NSApp.isHidden
    }
    @objc private func monitorVisibilityChanged() { refreshMonitoring() }
    func refreshMonitoring() {
        guard monitoringVisible else { return }
        if let session = selected {
            monitorBar.update(SessionMonitoringService.shared.presentation(for: session), endpoint: session.monitoringEndpointLabel)
        } else { monitorBar.update(ResourceMonitorPresentation(), endpoint: nil) }
    }
}
