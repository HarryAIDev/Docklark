import AppKit
import SessionCore

@MainActor
final class SessionPaneView: NSView {
    weak var controller: SessionPaneController?
}

@MainActor
final class SessionPaneController: NSViewController {
    let id: UUID
    weak var workspace: SessionWindowController?
    let tabBar = HorizontalBar(height: 34)
    private(set) var tabButtons: [SessionTabButton] = []
    private var shownID: UUID?
    private let quickBar = HorizontalBar()
    let terminalContainer = TerminalBackgroundView(frame: .zero)
    private let status = label("未连接", small: true)
    private let target = label("仅当前会话", small: true)
    private let transferLabel = label("拖拽文件到终端上传；远端 sz 下载。", small: true)
    private let progress = NSProgressIndicator()
    private let groups = NSPopUpButton(frame: .zero, pullsDown: false)
    private let composer = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 40))
    private var cancelButton: NSButton!
    private var sendButton: NSButton!
    private var executeButton: NSButton!
    private var stagedTarget: UUID?
    private var stagedDanger = false
    var state: WorkspacePane? { workspace?.layout.pane(id) }
    var selected: SSHSession? { state?.selected.flatMap { workspace?.session($0) } }
    init(id: UUID, workspace: SessionWindowController) {
        self.id = id; self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
        let root = SessionPaneView(frame: NSRect(x: 0, y: 0, width: 420, height: 340)); root.controller = self; view = root
        buildInterface(); reloadCatalog()
    }
    required init?(coder: NSCoder) { fatalError("Use init(id:workspace:)") }
    private func buildInterface() {
        groups.target = self; groups.action = #selector(groupChanged)
        groups.widthAnchor.constraint(equalToConstant: 125).isActive = true
        let editCommands = ActionButton("管理命令") { [weak self] in self?.workspace?.onManageCommands?() }
        let quickRow = NSStackView(views: [groups, quickBar, editCommands]); quickRow.spacing = 6
        quickBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        progress.isIndeterminate = false; progress.minValue = 0; progress.maxValue = 1
        progress.style = .bar; progress.widthAnchor.constraint(equalToConstant: 160).isActive = true
        cancelButton = ActionButton("取消传输") { [weak self] in self?.selected?.cancelTransfer() }
        let transferRow = NSStackView(views: [transferLabel, progress, cancelButton]); transferRow.spacing = 8
        transferLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        composer.minSize = .zero; composer.isRichText = false; composer.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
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
        target.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        transferLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let content = view
        for child in [tabBar, terminalContainer, footer, status] {
            child.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(child)
        }
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: content.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: content.leadingAnchor), tabBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            terminalContainer.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            terminalContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor), terminalContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            terminalContainer.bottomAnchor.constraint(equalTo: footer.topAnchor), terminalContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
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
            } else {
                let hint = NSTextField(wrappingLabelWithString: "Docklark\n\n从顶部收藏打开连接，或点击“新建连接”。\n拖动标签可分屏或移到独立窗口。")
                hint.textColor = .secondaryLabelColor; pin(hint, to: terminalContainer, inset: 24)
            }
        }
        var items: [NSView] = []; tabButtons = []
        for (index, tabID) in state.tabs.enumerated() {
            guard let session = workspace?.session(tabID) else { continue }
            let button = SessionTabButton(session: session, index: index, selected: tabID == state.selected, pane: self)
            tabButtons.append(button)
            let close = ActionButton("×") { [weak self] in self?.workspace?.closeTab(tabID) }
            close.toolTip = "关闭此标签"
            let row = NSStackView(views: [button, close]); row.spacing = 0; items.append(row)
        }
        items.append(ActionButton("＋") { [weak self] in
            guard let self else { return }; self.workspace?.activatePane(self.id); self.workspace?.onManageConnections?()
        })
        tabBar.replace(items); refreshStatus()
    }
    func refreshStatus() {
        guard let s = selected else {
            status.stringValue = "未连接"; target.stringValue = "仅当前标签"
            [cancelButton, sendButton, executeButton].forEach { $0?.isEnabled = false }
            progress.doubleValue = 0; transferLabel.stringValue = "拖拽文件到终端上传；远端 sz 下载。"; return
        }
        let dimensions = s.terminal.terminalDimensions
        status.stringValue = "\(s.configuration.endpointLabel) | \(s.statusText) | \(dimensions.cols)×\(dimensions.rows)"
        status.toolTip = status.stringValue
        target.stringValue = "仅当前标签：\(s.displayName) · \(s.id.uuidString.prefix(8))"
        transferLabel.stringValue = s.transferText.isEmpty ? "拖拽文件到此终端上传；目标以终端为准。" : s.transferText
        transferLabel.toolTip = transferLabel.stringValue
        progress.doubleValue = s.transferFraction; cancelButton.isEnabled = s.isTransferring
        sendButton.isEnabled = s.canSendCommands; executeButton.isEnabled = s.canSendCommands
    }
    private func useCommand(_ command: QuickCommand) {
        guard let s = selected, s.canSendCommands else { message("请先确认输入位置", "完成登录并进入目标主机 shell 后，勾选工具栏“已进入 Shell”。文件传输期间不能发送命令。"); return }
        if command.mode == .preview {
            composer.string = command.text; stagedTarget = s.id; stagedDanger = command.dangerous
            view.window?.makeFirstResponder(composer)
        } else { deliver(command.text, to: s.id, execute: command.mode == .execute, dangerous: command.dangerous) }
    }
    private func sendComposer(execute: Bool) {
        guard let s = selected, stagedTarget == nil || stagedTarget == s.id else { message("目标会话已变化", "请重新选择快捷命令。"); return }
        deliver(composer.string, to: s.id, execute: execute, dangerous: stagedDanger)
    }
    private func deliver(_ text: String, to id: UUID, execute: Bool, dangerous: Bool) {
        guard let s = workspace?.session(id), s.canSendCommands, state?.selected == id else { return }
        if dangerous && !confirm("向“\(s.displayName)”发送危险命令？", "\(s.configuration.endpointLabel)\n\n\(text.prefix(500))", accept: execute ? "确认执行" : "确认发送") { return }
        guard state?.selected == id, s.canSendCommands else { message("会话状态已变化，未发送"); return }
        s.sendCommand(text, execute: execute)
    }
}
