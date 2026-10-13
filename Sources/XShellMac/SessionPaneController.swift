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
    private let quickBar = HorizontalBar()
    let terminalContainer = TerminalBackgroundView(frame: .zero)
    private let status = label("未连接", small: true)
    private let target = label("仅当前会话", small: true)
    private let groups = NSPopUpButton(frame: .zero, pullsDown: false)
    let composer = CommandComposerView(frame: NSRect(x: 0, y: 0, width: 700, height: 22))
    let monitorBar = ResourceMonitorBar()
    let resourceMonitor = ResourceMonitor()
    private var systemSleeping = false
    private var footer: NSStackView!
    private var terminalWithFooter: NSLayoutConstraint!
    private var terminalWithoutFooter: NSLayoutConstraint!
    private var shownGeneration: UUID?
    private var stagedTarget: UUID?
    private var stagedDanger = false
    var state: WorkspacePane? { workspace?.layout.pane(id) }
    var selected: SSHSession? { state?.selected.flatMap { workspace?.session($0) } }
    init(id: UUID, workspace: SessionWindowController) {
        self.id = id; self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
        let root = SessionPaneView(frame: NSRect(x: 0, y: 0, width: 420, height: 340)); root.controller = self; view = root
        buildInterface(); reloadCatalog()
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
        groups.target = self; groups.action = #selector(groupChanged)
        groups.widthAnchor.constraint(equalToConstant: 125).isActive = true
        let editCommands = ActionButton("管理命令") { [weak self] in self?.workspace?.onManageCommands?() }
        let quickRow = NSStackView(views: [groups, quickBar, editCommands]); quickRow.spacing = 6
        quickBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        composer.minSize = .zero; composer.isRichText = false; composer.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        composer.isAutomaticQuoteSubstitutionEnabled = false; composer.isAutomaticDashSubstitutionEnabled = false
        composer.isVerticallyResizable = true; composer.isHorizontallyResizable = false; composer.autoresizingMask = [.width]
        composer.textContainerInset = NSSize(width: 4, height: 3)
        composer.textContainer?.widthTracksTextView = true
        composer.textContainer?.heightTracksTextView = false
        // 明确几何数值类型，避免 NSSize 的 CGFloat / Double 构造重载歧义。
        composer.textContainer?.containerSize.height = CGFloat.greatestFiniteMagnitude
        composer.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let composeScroll = NSScrollView(); composeScroll.documentView = composer
        composeScroll.hasVerticalScroller = true; composeScroll.borderType = .bezelBorder
        composeScroll.autohidesScrollers = true; composeScroll.scrollerStyle = .overlay
        composeScroll.heightAnchor.constraint(equalToConstant: 26).isActive = true
        composeScroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        composer.onSubmit = { [weak self] in self?.sendComposer() }
        composer.toolTip = "回车执行 · Shift + 回车换行；密码 / 验证码按终端提示输入"
        let composeRow = NSStackView(views: [composeScroll]); composeRow.spacing = 6
        let footer = NSStackView(views: [monitorBar, quickRow, target, composeRow]); self.footer = footer
        footer.orientation = .vertical; footer.alignment = .leading; footer.spacing = 3
        footer.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 5, right: 8)
        for row in [monitorBar, quickRow, composeRow] { row.widthAnchor.constraint(equalTo: footer.widthAnchor, constant: -16).isActive = true }
        target.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let content = view
        for child in [tabBar, terminalContainer, footer, status] {
            child.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(child)
        }
        terminalWithFooter = terminalContainer.bottomAnchor.constraint(equalTo: footer.topAnchor)
        terminalWithoutFooter = terminalContainer.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -3)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: content.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: content.leadingAnchor), tabBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            terminalContainer.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            terminalContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor), terminalContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            terminalWithFooter, terminalContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor), footer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -3),
            target.widthAnchor.constraint(lessThanOrEqualTo: footer.widthAnchor, constant: -16),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8), status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -5)
        ])
    }
    func reloadCatalog() {
        guard let store = workspace?.store else { return }
        let previous = groups.titleOfSelectedItem
        let all = ["全部命令"] + Array(Set(store.value.commands.map(\.group))).sorted()
        groups.removeAllItems(); groups.addItems(withTitles: all)
        if let previous, all.contains(previous) { groups.selectItem(withTitle: previous) }
        renderCommands()
    }
    private func renderCommands() {
        let group = groups.indexOfSelectedItem == 0 ? nil : groups.titleOfSelectedItem
        let values = (workspace?.store.value.commands ?? []).filter { group == nil || $0.group == group }
        let buttons: [NSView] = values.map { command in
            let button = ActionButton((command.dangerous ? "⚠ " : "") + command.name) { [weak self] in self?.useCommand(command) }
            button.toolTip = "\(command.group) · \(command.mode.title)\n\(command.text)"; return button
        }
        quickBar.replace(buttons.isEmpty ? [label("点击“管理命令”添加底部按钮", small: true)] : buttons)
    }
    @objc private func groupChanged() { renderCommands() }
    func refresh() {
        guard let state else { return }
        if shownID != state.selected || terminalContainer.subviews.isEmpty {
            shownID = state.selected; stagedTarget = nil; stagedDanger = false; composer.string = ""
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
        footer.isHidden = isHome
        if terminalWithFooter.isActive == isHome {
            NSLayoutConstraint.deactivate([terminalWithFooter, terminalWithoutFooter])
            (isHome ? terminalWithoutFooter : terminalWithFooter)?.isActive = true
        }
        var items: [NSView] = []; tabButtons = []
        for (index, tabID) in state.tabs.enumerated() {
            guard let tab = workspace?.tab(tabID) else { continue }
            let button = SessionTabButton(tab: tab, index: index, selected: tabID == state.selected, pane: self)
            tabButtons.append(button)
            items.append(button)
        }
        items.append(ActionButton("＋") { [weak self] in
            guard let self else { return }; self.workspace?.activatePane(self.id); self.workspace?.addHomeTab()
        })
        tabBar.replace(items); refreshStatus()
    }
    func refreshStatus() {
        refreshMonitoring()
        terminalContainer.terminalColor = selected?.terminal.nativeBackgroundColor
        guard let s = selected else {
            status.stringValue = "未连接"; target.stringValue = "仅当前标签"
            status.toolTip = nil
            composer.isEditable = false; return
        }
        if shownGeneration != s.inputGeneration {
            shownGeneration = s.inputGeneration; composer.string = ""; stagedTarget = nil; stagedDanger = false
        }
        let dimensions = s.terminal.terminalDimensions
        status.stringValue = "\(s.endpointLabel) | \(s.statusText) | \(dimensions.cols)×\(dimensions.rows)"
        status.toolTip = status.stringValue
        target.stringValue = "目标：\(s.endpointLabel) · 仅当前标签 · 回车执行 / Shift + 回车换行"
        composer.isEditable = true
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
        else if session?.lastManualInvocation != nil { reason = "手动 SSH 暂不支持资源采集" }
        else { reason = "连接后采集 Linux 资源" }
        let target = monitoringVisible && session?.isTransferring == false ? session?.resourceMonitorTarget : nil
        resourceMonitor.configure(target: target, interval: monitorBar.preferences.interval,
                                  enabled: monitorBar.preferences.isEnabled, idleReason: reason)
        monitorBar.update(resourceMonitor.presentation, endpoint: session?.endpointLabel)
    }
    private func useCommand(_ command: QuickCommand) {
        guard let s = selected, s.canSendCommands else { message("暂不能发送命令", "当前终端无法输入或正在传输文件。"); return }
        if command.mode == .preview {
            composer.string = command.text; stagedTarget = s.id; stagedDanger = command.dangerous
            view.window?.makeFirstResponder(composer)
        } else { deliver(command.text, to: s.id, execute: command.mode == .execute, dangerous: command.dangerous) }
    }
    func sendComposer() {
        guard !composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let s = selected, stagedTarget == nil || stagedTarget == s.id else { message("目标会话已变化", "请重新选择快捷命令。"); return }
        if deliver(composer.string, to: s.id, execute: true, dangerous: stagedDanger, focusTerminal: false) {
            composer.string = ""; composer.scrollRangeToVisible(NSRange(location: 0, length: 0))
            stagedTarget = nil; stagedDanger = false
        }
    }
    @discardableResult
    private func deliver(_ text: String, to id: UUID, execute: Bool, dangerous: Bool, focusTerminal: Bool = true) -> Bool {
        guard let s = workspace?.session(id), s.canSendCommands, state?.selected == id,
              shownGeneration == s.inputGeneration else { message("命令未发送", "终端无法输入、正在传输，或目标已变化。"); return false }
        let generation = s.inputGeneration
        if dangerous && !confirm("向“\(s.displayName)”发送危险命令？", "\(s.endpointLabel)\n\n\(text.prefix(500))", accept: execute ? "确认执行" : "确认发送") { return false }
        guard state?.selected == id, s.canSendCommands, s.inputGeneration == generation else { message("会话状态已变化，未发送"); return false }
        return s.sendCommand(text, execute: execute, expectedGeneration: generation, focusTerminal: focusTerminal)
    }
}
