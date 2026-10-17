import AppKit
import SessionCore

@MainActor
final class SessionPaneView: NSView {
    weak var controller: SessionPaneController?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); controller?.refreshMonitoring() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); controller?.updateAccent() }
}

@MainActor
final class SessionPaneController: NSViewController {
    let id: UUID
    weak var workspace: SessionWindowController?
    let tabBar = HorizontalBar(height: 30, overlayScrolling: true, row: SessionTabRow())
    private(set) var tabButtons: [SessionTabButton] = []
    private var shownID: UUID?
    let terminalContainer = TerminalBackgroundView(frame: .zero)
    let accentStrip = NSView()
    let monitorBar = ResourceMonitorBar()
    private let monitorHost = NSView()
    private(set) var monitorOverflow: HorizontalOverflowView!
    private var terminalMinimumHeight: NSLayoutConstraint!
    let resourceMonitor = ResourceMonitor()
    private var systemSleeping = false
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
        resourceMonitor.onChange = { [weak self] in
            guard let self else { return }
            self.monitorBar.update(self.resourceMonitor.presentation, endpoint: self.selected?.endpointLabel)
        }
        resourceMonitor.canPoll = { [weak self] in
            guard let self else { return false }
            return self.monitoringVisible && self.selected?.resourceMonitorTarget != nil && self.selected?.isTransferring == false
        }
        monitorBar.onPreferencesChanged = { [weak self] in self?.refreshMonitoring() }
        monitorBar.onRefresh = { [weak self] in self?.resourceMonitor.refreshNow() }
        for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(monitorVisibilityChanged), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(monitorWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(monitorDidWake), name: NSWorkspace.didWakeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("Use init(id:workspace:)") }
    private func buildInterface() {
        tabBar.scrollsVerticallyToHorizontally = true; tabBar.coordinatesButtonHover = true
        tabBar.row.alignment = .bottom
        tabBar.row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 0, right: 6)
        accentStrip.wantsLayer = true
        accentStrip.identifier = NSUserInterfaceItemIdentifier("Docklark.TabAccent")
        monitorBar.scrollsAllMetrics = true
        monitorOverflow = HorizontalOverflowView(content: monitorBar, height: 30, minimumWidth: monitorBar.scrollingContentWidth)
        monitorHost.addSubview(monitorOverflow)
        monitorBar.onContentWidthChanged = { [weak self] in
            guard let self else { return }; self.monitorOverflow.minimumContentWidth = self.monitorBar.scrollingContentWidth
        }
        let stack = NSStackView(views: [tabBar, accentStrip, terminalContainer, monitorHost])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 0; stack.detachesHiddenViews = true
        stack.distribution = .fill
        for child in [tabBar, accentStrip, terminalContainer, monitorHost] {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        terminalContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        terminalMinimumHeight = terminalContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: WorkspaceTerminalSizing.minimum(for: selected?.terminal).height)
        NSLayoutConstraint.activate([
            accentStrip.heightAnchor.constraint(equalToConstant: 3),
            terminalMinimumHeight,
            monitorHost.heightAnchor.constraint(equalToConstant: 38),
            monitorOverflow.leadingAnchor.constraint(equalTo: monitorHost.leadingAnchor, constant: 8),
            monitorOverflow.trailingAnchor.constraint(equalTo: monitorHost.trailingAnchor, constant: -8),
            monitorOverflow.topAnchor.constraint(equalTo: monitorHost.topAnchor, constant: 3)
        ])
        pin(stack, to: view); applyVisibility()
    }
    func updateTerminalMinimum() {
        let height = WorkspaceTerminalSizing.minimum(for: selected?.terminal).height
        if terminalMinimumHeight.constant != height { terminalMinimumHeight.constant = height }
    }
    func applyVisibility() {
        guard let preferences = workspace?.viewPreferences else { return }
        tabBar.isHidden = !preferences.isVisible(.tabs)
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
    }
    func refreshStatus() {
        refreshMonitoring()
        updateAccent()
        terminalContainer.terminalColor = selected?.terminal.nativeBackgroundColor
        let session = selected
        let size = session?.terminal.terminalDimensions
        monitorBar.updateConnection(endpoint: session?.endpointLabel, status: session?.statusText ?? L10n.text("common.not_connected"),
            state: session?.state ?? .idle, dimensions: size.map { "\($0.cols)×\($0.rows)" })
    }
    override func viewDidAppear() { super.viewDidAppear(); refreshMonitoring() }
    override func viewWillDisappear() { resourceMonitor.stop(); super.viewWillDisappear() }
    private var monitoringVisible: Bool {
        !systemSleeping && view.window?.isVisible == true && view.window?.isMiniaturized == false &&
            !view.isHiddenOrHasHiddenAncestor && !monitorHost.isHidden && !NSApp.isHidden
    }
    @objc private func monitorVisibilityChanged() { refreshMonitoring() }
    @objc private func monitorWillSleep() { systemSleeping = true; refreshMonitoring() }
    @objc private func monitorDidWake() { systemSleeping = false; refreshMonitoring() }
    func refreshMonitoring() {
        let session = selected
        let reason: String
        if systemSleeping { reason = L10n.text("session_pane_controller.system_sleeping_monitoring_paused") }
        else if !monitoringVisible { reason = L10n.text("common.window_hidden_monitoring_paused") }
        else if session?.isTransferring == true { reason = L10n.text("session_pane_controller.file_transfer_active_monitoring_paused") }
        else { reason = session?.auxiliaryUnavailableReason ?? L10n.text("common.connect_to_monitor_linux_macos_resources") }
        let target = monitoringVisible && session?.isTransferring == false ? session?.resourceMonitorTarget : nil
        resourceMonitor.configure(target: target, interval: monitorBar.preferences.interval,
                                  enabled: monitorBar.preferences.isEnabled, idleReason: reason)
        monitorBar.update(resourceMonitor.presentation, endpoint: session?.endpointLabel)
    }
}
