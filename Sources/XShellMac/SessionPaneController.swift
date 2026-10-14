import AppKit
import SessionCore

@MainActor
final class SessionPaneView: NSView {
    weak var controller: SessionPaneController?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); controller?.refreshMonitoring() }
}

@MainActor
final class SessionPaneController: NSViewController {
    let id: UUID
    weak var workspace: SessionWindowController?
    let tabBar = HorizontalBar(height: 34, overlayScrolling: true)
    private(set) var tabButtons: [SessionTabButton] = []
    private var shownID: UUID?
    let terminalContainer = TerminalBackgroundView(frame: .zero)
    private let status = label("未连接", small: true)
    let monitorBar = ResourceMonitorBar()
    let resourceMonitor = ResourceMonitor()
    private var systemSleeping = false
    private var terminalWithMonitor: NSLayoutConstraint!
    private var terminalWithoutMonitor: NSLayoutConstraint!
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
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for child in [tabBar, terminalContainer, monitorBar, status] {
            child.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(child)
        }
        terminalWithMonitor = terminalContainer.bottomAnchor.constraint(equalTo: monitorBar.topAnchor, constant: -3)
        terminalWithoutMonitor = terminalContainer.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -3)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: view.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: view.leadingAnchor), tabBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            terminalContainer.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            terminalContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor), terminalContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            terminalWithMonitor, terminalContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 100),
            monitorBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            monitorBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            monitorBar.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -3),
            status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            status.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8), status.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -5)
        ])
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
        let isHome = selected == nil
        monitorBar.isHidden = isHome
        if terminalWithMonitor.isActive == isHome {
            NSLayoutConstraint.deactivate([terminalWithMonitor, terminalWithoutMonitor])
            (isHome ? terminalWithoutMonitor : terminalWithMonitor)?.isActive = true
        }
        var items: [NSView] = []; tabButtons = []
        for (index, tabID) in state.tabs.enumerated() {
            guard let tab = workspace?.tab(tabID) else { continue }
            let button = SessionTabButton(tab: tab, index: index, selected: tabID == state.selected, pane: self)
            tabButtons.append(button); items.append(button)
        }
        items.append(ActionButton("＋") { [weak self] in
            guard let self else { return }; self.workspace?.activatePane(self.id); self.workspace?.addHomeTab()
        })
        tabBar.replace(items); refreshStatus()
    }
    func refreshStatus() {
        refreshMonitoring()
        terminalContainer.terminalColor = selected?.terminal.nativeBackgroundColor
        guard let session = selected else { status.stringValue = "未连接"; status.toolTip = nil; return }
        let size = session.terminal.terminalDimensions
        status.stringValue = "\(session.endpointLabel) | \(session.statusText) | \(size.cols)×\(size.rows)"
        status.toolTip = status.stringValue
    }
    override func viewDidAppear() { super.viewDidAppear(); refreshMonitoring() }
    override func viewWillDisappear() { resourceMonitor.stop(); super.viewWillDisappear() }
    private var monitoringVisible: Bool {
        !systemSleeping && view.window?.isVisible == true && view.window?.isMiniaturized == false &&
            !view.isHiddenOrHasHiddenAncestor && !NSApp.isHidden
    }
    @objc private func monitorVisibilityChanged() { refreshMonitoring() }
    @objc private func monitorWillSleep() { systemSleeping = true; refreshMonitoring() }
    @objc private func monitorDidWake() { systemSleeping = false; refreshMonitoring() }
    func refreshMonitoring() {
        let session = selected
        let reason: String
        if systemSleeping { reason = "系统休眠 · 暂停采集" }
        else if !monitoringVisible { reason = "窗口不可见 · 暂停采集" }
        else if session?.isTransferring == true { reason = "文件传输中 · 暂停采集" }
        else { reason = session?.auxiliaryUnavailableReason ?? "连接后采集 Linux / macOS 资源" }
        let target = monitoringVisible && session?.isTransferring == false ? session?.resourceMonitorTarget : nil
        resourceMonitor.configure(target: target, interval: monitorBar.preferences.interval,
                                  enabled: monitorBar.preferences.isEnabled, idleReason: reason)
        monitorBar.update(resourceMonitor.presentation, endpoint: session?.endpointLabel)
    }
}
