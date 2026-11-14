import AppKit
import SessionCore
import UniformTypeIdentifiers

@MainActor
final class ToolTableView: NSTableView {
    override func drawBackground(inClipRect rect: NSRect) {
        super.drawBackground(inClipRect: rect)
        let end = numberOfRows > 0 ? self.rect(ofRow: numberOfRows - 1).maxY : 0
        let top = max(rect.minY, end)
        NSColor.textBackgroundColor.setFill()
        NSRect(x: rect.minX, y: top, width: rect.width, height: max(0, rect.maxY - top)).fill()
    }
}

@MainActor
final class OverviewCardButton: ToolHoverButton {
    private let values: [String]
    private let displayLines: [String]
    private var handler: () -> Void
    init(values: [String], lines: [String]? = nil, action: @escaping () -> Void) {
        self.values = values
        displayLines = lines ?? (values.count >= 8 ? [
            values[0], "CPU " + values[1] + "    RAM " + values[2] + "    " + toolText("磁盘 ", "Disk ") + values[3],
            "↓ RX " + values[4] + "    ↑ TX " + values[5], values[6] + " · " + values[7],
        ] : values)
        handler = action
        super.init(frame: .zero)
        isBordered = false
        target = self
        self.action = #selector(invoke)
        title = values.joined(separator: " · ")
        setAccessibilityLabel(title)
        heightAnchor.constraint(equalToConstant: 112).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("Use init(values:action:)") }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 112) }
    @objc private func invoke() { handler() }
    override func draw(_ dirtyRect: NSRect) {
        (isHighlighted || state == .on ? NSColor.selectedContentBackgroundColor : NSColor.controlBackgroundColor).setFill()
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        card.fill()
        NSColor.separatorColor.setStroke()
        card.lineWidth = 0.5
        card.stroke()
        ToolButtonAppearance.drawHover(on: self, hovered: hoverFeedback.isHovered)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        for (index, text) in displayLines.prefix(4).enumerated() {
            (text as NSString).draw(
                in: NSRect(x: 14, y: 10 + CGFloat(index) * 24, width: bounds.width - 28, height: 20),
                withAttributes: [
                    .font: index == 0
                        ? NSFont.systemFont(ofSize: 13, weight: .semibold)
                        : NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: isHighlighted || state == .on ? NSColor.selectedControlTextColor
                        : (index == 3 ? NSColor.secondaryLabelColor : NSColor.labelColor),
                    .paragraphStyle: paragraph,
                ])
        }
    }
}

enum ToolCenterPage: CaseIterable {
    case overview, connections, sessions, commands, processes, containers, forwarding, themes, transfers
    var title: String {
        switch self {
        case .overview: toolText("概览", "Overview")
        case .connections: toolText("连接", "Connections")
        case .sessions: toolText("会话", "Sessions")
        case .commands: toolText("快捷命令", "Commands")
        case .processes: toolText("进程", "Processes")
        case .containers: toolText("容器", "Containers")
        case .forwarding: toolText("端口转发", "Forwarding")
        case .themes: toolText("主题", "Themes")
        case .transfers: toolText("文件与传输", "Files & transfers")
        }
    }
}

@MainActor
final class ToolCenterCoordinator {
    static let shared = ToolCenterCoordinator()
    private(set) var controller: ToolCenterController?
    func show(
        store: CatalogStore, page: ToolCenterPage = .overview, workspace: SessionWindowController? = nil,
        onConnect: ((ConnectionProfile) -> Void)? = nil, session: SSHSession? = nil
    ) {
        if controller?.store !== store {
            controller?.close()
            controller = ToolCenterController(store: store)
        }
        if let workspace { controller?.preferredWorkspace = workspace }
        if let onConnect { controller?.onOpenConnection = onConnect }
        if let session { controller?.selectSession(session) }
        controller?.show(page)
    }
}

@MainActor
final class ToolCenterController: NSWindowController, NSWindowDelegate, NSTableViewDelegate, NSTableViewDataSource,
    NSSearchFieldDelegate
{
    let store: CatalogStore
    var onOpenConnection: ((ConnectionProfile) -> Void)?
    var runForwardEditor: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    weak var preferredWorkspace: SessionWindowController?
    private(set) var page: ToolCenterPage = .overview
    private let search = NSSearchField()
    private let sessionPicker = ToolPopUpButton()
    private let table = ToolTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let host = NSView()
    private let tableHost = NSView()
    private let actions = NSStackView()
    private let cards = ToolDocumentStack()
    private let cardsScroll = NSScrollView()
    private let tableScroll = NSScrollView()
    private var tableMode = true
    private var rows: [(key: String, values: [String])] = []
    private var shownRows: [(key: String, values: [String])] = []
    private var pickerSignature = ""
    private var selectedSessionLabel = ""
    private var selectedSessionID: UUID?
    private var processEntries: [RemoteProcessEntry] = []
    private let processConsumer = UUID()
    private var processRevision = -1
    private var containers: [RemoteContainer] = []
    private var forwardRules: [SSHPortForward] = []
    private var forwarding: [String: SSHForwardRuntimeState] = [:]
    private var errorStates: [String: String] = [:]
    private var mutations: [String: () -> Void] = [:]
    private var cancelRemote: (() -> Void)?
    private var jobEpoch = UUID()
    private var lastRemote = Date.distantPast
    private var timer: Timer?
    private var embedded: [ToolCenterPage: NSWindowController] = [:]
    private var theme: ThemeCenterController?
    private var resources: NSWindowController?
    private var logWindow: ContainerLogController?
    private var rowsSource: UUID?
    private var rowsGeneration: UUID?
    private var sourceIdentity: String?
    private var rebuilding = false
    private var navigationButtons: [ToolCenterPage: ToolNavigationButton] = [:]

    typealias QueryRunner = (RemoteMonitorTarget, String, Int, @escaping (Result<Data, ResourceMonitorError>) -> Void) -> () -> Void
    private let queryRunner: QueryRunner
    private let processes: ProcessSnapshotService
    private enum Action: String {
        case reveal, resources, files, processes, containers, forwarding, rename, close, export
        case details, terminate, start, stop, restart, logs, shell, newForward, editForward, compose
    }
    private var actionButtons: [Action: NSButton] = [:]

    init(store: CatalogStore, processes: ProcessSnapshotService = .shared,
         queryRunner: @escaping QueryRunner = { target, command, limit, done in
             RemoteToolExecutor.run(target: target, command: command, maximumBytes: limit, completion: done)
         }) {
        self.processes = processes
        self.queryRunner = queryRunner
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = toolText("工具中心 · Docklark", "Tools · Docklark")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 1120, height: 600)
        let sidebar = NSStackView()
        sidebar.orientation = .vertical
        sidebar.alignment = .leading
        sidebar.spacing = 6
        let heading = label("Docklark")
        heading.font = .systemFont(ofSize: 19, weight: .semibold)
        sidebar.addArrangedSubview(heading)
        for item in ToolCenterPage.allCases {
            let button = ToolNavigationButton(item.title) { [weak self] in self?.selectPage(item) }
            button.identifier = NSUserInterfaceItemIdentifier("Docklark.Tools." + String(describing: item))
            button.alignment = .left
            button.isBordered = false
            button.toolTip = item.title
            button.heightAnchor.constraint(equalToConstant: 32).isActive = true
            sidebar.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: sidebar.widthAnchor).isActive = true
            navigationButtons[item] = button
        }
        sidebar.addArrangedSubview(NSView())
        let root = NSStackView(views: [sidebar, host])
        root.spacing = 18
        root.alignment = .top
        root.distribution = .fill
        window.contentView = NSView()
        pin(root, to: window.contentView!, inset: 16)
        sidebar.widthAnchor.constraint(equalToConstant: 109).isActive = true
        host.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -127).isActive = true
        sidebar.heightAnchor.constraint(equalTo: root.heightAnchor).isActive = true
        host.heightAnchor.constraint(equalTo: root.heightAnchor).isActive = true
        search.delegate = self
        search.placeholderString = toolText("搜索名称、主机、用户、目录或命令", "Search name, host, user, folder or command")
        sessionPicker.target = self
        sessionPicker.action = #selector(sessionChanged)
        sessionPicker.setAccessibilityLabel(toolText("已有 SSH 会话", "Existing SSH session"))
        let refresh = ToolActionButton(toolText("立即刷新", "Refresh now")) { [weak self] in
            if let self, self.page == .processes, let session = self.source { self.processes.refresh(session) }
            self?.lastRemote = .distantPast
            self?.tick()
        }
        let switchMode = ToolActionButton(toolText("表格／卡片", "Table / cards")) { [weak self] in
            guard let self else { return }
            self.tableMode.toggle()
            self.filterRows()
        }
        let header = NSStackView(views: [search, sessionPicker, refresh, switchMode])
        header.spacing = 8
        header.distribution = .fill
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sessionPicker.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true
        actions.spacing = 6
        let stack = NSStackView(views: [header, actions, tableHost, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        pin(stack, to: tableHostPlaceholder(), inset: 0)
        for child in [header, actions, tableHost, status] {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        tableHost.setContentHuggingPriority(.defaultLow, for: .vertical)
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 34
        table.usesAlternatingRowBackgroundColors = true
        table.target = self
        table.doubleAction = #selector(openRow)
        table.allowsEmptySelection = true
        table.identifier = NSUserInterfaceItemIdentifier("Docklark.Tools.Table")
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = true
        cards.orientation = .vertical
        cards.alignment = .leading
        cards.spacing = 10
        cardsScroll.documentView = cards
        cardsScroll.hasVerticalScroller = true
        cards.translatesAutoresizingMaskIntoConstraints = false
        cards.widthAnchor.constraint(equalTo: cardsScroll.contentView.widthAnchor).isActive = true
        pin(tableScroll, to: tableHost)
        pin(cardsScroll, to: tableHost)
        cardsScroll.isHidden = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(monitorChanged), name: SessionMonitoringService.changed, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(processesChanged), name: ProcessSnapshotService.changed, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(catalogChanged), name: CatalogStore.changed, object: store)
        NotificationCenter.default.addObserver(
            self, selector: #selector(targetChanged), name: SSHSession.lifecycleChanged, object: nil)
        window.center()
    }
    // Dedicated list content remains alive while another page embeds an existing controller.
    private let listContent = NSView()
    private func tableHostPlaceholder() -> NSView { listContent }
    required init?(coder: NSCoder) { fatalError("Use init(store:)") }
    private var allSessions: [(SessionWindowController, SSHSession)] {
        SessionMoveCoordinator.shared.registeredWorkspaces.flatMap { w in w.sessions.map { (w, $0) } }
    }
    private var source: SSHSession? {
        if let selectedSessionID { return allSessions.first(where: { $0.1.id == selectedSessionID })?.1 }
        return preferredWorkspace?.selected ?? allSessions.first(where: { $0.1.state == .connected })?.1
    }

    func show(_ page: ToolCenterPage) {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        selectPage(page)
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
    }
    func selectPage(_ page: ToolCenterPage) {
        processes.release(processConsumer)
        processRevision = -1
        cancelRemote?()
        cancelRemote = nil
        jobEpoch = UUID()
        self.page = page
        lastRemote = .distantPast
        rows = []
        shownRows = []
        processEntries = []
        containers = []
        table.deselectAll(nil)
        for (item, button) in navigationButtons {
            button.isCurrentPage = item == page
        }
        host.subviews.forEach { $0.removeFromSuperview() }
        window?.title = page.title + " · Docklark"
        if page == .connections || page == .commands {
            let controller: CatalogManagerController
            if let existing = embedded[page] as? CatalogManagerController {
                controller = existing
            } else {
                controller = CatalogManagerController(
                    kind: page == .connections ? .connections : .commands, store: store)
                controller.onConnect = { [weak self] profile in
                    guard let self else { return }
                    if let onOpenConnection = self.onOpenConnection {
                        onOpenConnection(profile)
                        return
                    }
                    guard
                        let workspace = self.preferredWorkspace
                            ?? SessionMoveCoordinator.shared.registeredWorkspaces.first
                    else { return }
                    workspace.open(profile)
                    workspace.window?.makeKeyAndOrderFront(nil)
                }
                embedded[page] = controller
            }
            if let content = embeddedContent[page] {
                pin(content, to: host)
            } else if let content = controller.window?.contentView {
                controller.window?.contentView = NSView()
                pin(content, to: host)
            }
            if let content = host.subviews.first {
                embeddedContent[page] = content
                controller.embeddedHost = content
            }
            controller.reload()
            return
        }
        if page == .themes {
            if theme == nil {
                theme = ThemeCenterController(
                    colors: preferredWorkspace?.colorSettings ?? .shared,
                    sessionProvider: { [weak self] in self?.source })
            }
            if let theme { pin(theme.view, to: host) }
            return
        }
        pin(listContent, to: host)
        configureTable()
        rebuildActions()
        refreshPicker()
        reloadLocal()
        tick()
    }
    private var embeddedContent: [ToolCenterPage: NSView] = [:]
    func selectSession(_ session: SSHSession) {
        selectedSessionID = session.id; sourceIdentity = nil; processRevision = -1
        selectedSessionLabel = session.displayName + " · " + session.monitoringEndpointLabel
        refreshPicker()
    }
    private func configureTable() {
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.tableColumns.forEach { table.removeTableColumn($0) }
        let headings: [String]
        switch page {
        case .overview:
            headings = [
                toolText("主机 / 配置", "Host / profile"), "CPU", "RAM", toolText("磁盘", "Disk"), "↓ RX", "↑ TX",
                toolText("状态 / 更新时间", "Status / updated"), toolText("目录 / 会话", "Folder / sessions"),
            ]
        case .sessions:
            headings = [
                toolText("会话", "Session"), "SSH", toolText("窗口", "Window"), toolText("状态", "State"),
                toolText("新输出", "Unread"),
            ]
        case .processes: headings = ["PID", toolText("用户", "User"), "CPU % (ps)", "RSS", toolText("命令", "Command")]
        case .containers:
            headings = [
                toolText("容器", "Container"), toolText("镜像", "Image"), toolText("状态", "State"), toolText("端口", "Ports"),
                "CPU / RAM",
            ]
        case .forwarding:
            headings = [
                toolText("名称", "Name"), toolText("类型", "Type"), toolText("监听", "Listen"), toolText("目标", "Destination"),
                toolText("运行状态", "Runtime state"), toolText("随会话启动", "Auto-start"),
            ]
        case .transfers: headings = [toolText("主机", "Host"), toolText("传输任务", "Transfers"), toolText("状态", "State")]
        default: headings = []
        }
        for (i, heading) in headings.enumerated() {
            let column = NSTableColumn(identifier: .init(String(i)))
            column.title = heading
            column.width =
                page == .overview
                ? [240.0, 70, 70, 70, 110, 110, 190, 140][i] : i == 0 ? 170 : i == headings.count - 1 ? 280 : 130
            column.minWidth = 55
            column.sortDescriptorPrototype = NSSortDescriptor(key: String(i), ascending: true)
            table.addTableColumn(column)
        }
    }
    private func rebuildActions() {
        actions.arrangedSubviews.forEach {
            actions.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        actionButtons = [:]
        func add(_ id: Action, _ title: String, _ action: @escaping () -> Void) {
            let button = ToolActionButton(title, action: action)
            button.identifier = .init("Docklark.Tools.Action." + id.rawValue)
            actionButtons[id] = button
            actions.addArrangedSubview(button)
        }
        switch page {
        case .overview:
            add(.reveal, toolText("定位终端", "Reveal terminal")) { [weak self] in self?.openRow() }
            add(.resources, toolText("资源详情", "Resources")) { [weak self] in self?.showResources() }
            add(.files, toolText("文件", "Files")) { [weak self] in self?.openFiles() }
            add(.processes, toolText("进程", "Processes")) { [weak self] in
                self?.chooseSelectedHost()
                self?.selectPage(.processes)
            }
            add(.containers, toolText("容器", "Containers")) { [weak self] in
                self?.chooseSelectedHost()
                self?.selectPage(.containers)
            }
            add(.forwarding, toolText("转发", "Forwarding")) { [weak self] in
                self?.chooseSelectedHost()
                self?.selectPage(.forwarding)
            }
        case .sessions:
            add(.reveal, toolText("定位", "Reveal")) { [weak self] in self?.openRow() }
            add(.rename, toolText("重命名…", "Rename…")) { [weak self] in
                guard let (w, s) = self?.selectedSession() else { return }
                w.renameTab(s.id)
            }
            add(.close, toolText("关闭…", "Close…")) { [weak self] in
                guard let (w, s) = self?.selectedSession() else { return }
                w.closeTab(s.id)
            }
            add(.export, toolText("导出回滚文本…", "Export scrollback…")) { [weak self] in self?.exportOutput() }
        case .processes:
            add(.details, toolText("详情", "Details")) { [weak self] in self?.showProcessDetails() }
            add(.terminate, toolText("结束进程…", "Terminate process…")) { [weak self] in self?.terminateProcess() }
        case .containers:
            add(.compose, "Compose…") { [weak self] in
                guard let session = self?.source else { return }; DockerComposeCoordinator.shared.open(session)
            }
            add(.details, toolText("详情", "Details")) { [weak self] in self?.showContainerDetails() }
            for action in ["start", "stop", "restart", "logs", "shell"] {
                let names = [
                    "start": toolText("启动", "Start"), "stop": toolText("停止…", "Stop…"),
                    "restart": toolText("重启…", "Restart…"), "logs": toolText("日志", "Logs"),
                    "shell": toolText("容器终端", "Container terminal"),
                ]
                add(Action(rawValue: action)!, names[action]!) { [weak self] in self?.containerAction(action) }
            }
        case .forwarding:
            add(.start, toolText("启动所选", "Start selected")) { [weak self] in self?.toggleForward(true) }
            add(.stop, toolText("停止所选", "Stop selected")) { [weak self] in self?.toggleForward(false) }
            add(.newForward, toolText("新增规则…", "New rule…")) { [weak self] in self?.editForward() }
            add(.editForward, toolText("编辑规则…", "Edit rule…")) { [weak self] in self?.editForward(existing: true) }
        case .transfers: add(.files, toolText("打开文件与传输", "Open files & transfers")) { [weak self] in self?.openFiles() }
        default: break
        }
    }
    private func updateActions() {
        guard ![.connections, .commands, .themes].contains(page) else { return }
        let selected = selectedKey
        let session = source
        let identity = session.map { $0.id.uuidString + (page == .forwarding ? $0.inputGeneration : $0.monitoringGeneration).uuidString }
        let busy = identity.flatMap { mutations[$0] } != nil
        let currentRows = session.map { $0.id == rowsSource && (page == .forwarding ? $0.inputGeneration : $0.monitoringGeneration) == rowsGeneration } == true
        let remoteReady = currentRows && (page == .forwarding ? session?.canOpenSFTP == true : session?.resourceMonitorTarget != nil) && session?.isTransferring == false
        let canEditForwards = session.map { s in
            s.lastManualInvocation == nil && store.value.connections.contains { $0.id == s.profile.id }
        } == true
        let rule = forwardRules.first { $0.runtimeID == selected }
        let running = session.flatMap { s in rule.map {
            (forwarding[identity ?? ""] ?? SSHForwardRuntimeState()).isRunning(
                $0, launched: launchedForwards(s), connected: s.state == .connected)
        } } ?? false
        let forwardError = rule.map { errorStates[(identity ?? "") + $0.runtimeID] != nil } ?? false
        for (action, button) in actionButtons {
            switch page {
            case .containers:
                let hasContainer = containers.contains { $0.id == selected }
                button.isEnabled = action == .compose ? session?.canOpenSFTP == true : hasContainer && (action == .details || (remoteReady && !busy))
            case .processes:
                let process = processEntries.first { String($0.pid) == selected }
                button.isEnabled = process != nil && (action == .details || (remoteReady && !busy && process!.pid > 1))
            case .forwarding:
                switch action {
                case .newForward: button.isEnabled = canEditForwards
                case .editForward: button.isEnabled = canEditForwards && rule != nil && !running && !busy
                case .start: button.isEnabled = rule != nil && remoteReady && !busy && (!running || forwardError)
                case .stop: button.isEnabled = rule != nil && remoteReady && !busy && (running || forwardError)
                default: button.isEnabled = false
                }
            case .overview, .sessions:
                let target = selected.flatMap { key in allSessions.first { $0.1.id.uuidString == key }?.1 }
                button.isEnabled = target != nil && (action != .files || target?.canOpenSFTP == true)
            case .transfers:
                button.isEnabled = selected != nil
            default: break
            }
        }
        let emptyID = "Docklark.Tools.ConnectEmpty"
        var connect = actions.arrangedSubviews.first { $0.identifier?.rawValue == emptyID }
        if rows.isEmpty && connect == nil {
            let button = ActionButton(toolText("连接主机…", "Connect a host…")) { [weak self] in
                self?.preferredWorkspace?.onManageConnections?()
            }
            button.identifier = .init(emptyID)
            actions.addArrangedSubview(button)
            connect = button
        }
        connect?.isHidden = !rows.isEmpty
    }
    private func refreshPicker() {
        let list = allSessions.map(\.1).filter { $0.state == .connected && !$0.isAuxiliaryTool }
        if let selected = allSessions.first(where: { $0.1.id == selectedSessionID })?.1 {
            selectedSessionLabel = selected.displayName + " · " + selected.monitoringEndpointLabel
        }
        let signature = (list.map { $0.id.uuidString + $0.displayName + $0.monitoringEndpointLabel }
            + [selectedSessionID?.uuidString ?? "", selectedSessionLabel]).joined(separator: "\n")
        guard signature != pickerSignature || sessionPicker.numberOfItems == 0 else { return }
        pickerSignature = signature
        sessionPicker.removeAllItems()
        sessionPicker.addItem(withTitle: toolText("当前会话", "Current session"))
        for session in list {
            sessionPicker.addItem(withTitle: session.displayName + " · " + session.monitoringEndpointLabel)
            sessionPicker.lastItem?.representedObject = session.id
        }
        if let id = selectedSessionID {
            if let item = sessionPicker.itemArray.first(where: { $0.representedObject as? UUID == id }) {
                sessionPicker.select(item)
            } else {
                sessionPicker.addItem(withTitle: toolText("所选会话不可用：", "Selected session unavailable: ") + selectedSessionLabel)
                sessionPicker.lastItem?.representedObject = id
                sessionPicker.lastItem?.isEnabled = false
                sessionPicker.selectItem(at: sessionPicker.numberOfItems - 1)
            }
        }
    }
    @objc private func sessionChanged() {
        selectedSessionID = sessionPicker.selectedItem?.representedObject as? UUID
        cancelRemote?()
        cancelRemote = nil
        jobEpoch = UUID()
        processEntries = []
        containers = []
        rows = []; rowsSource = nil; rowsGeneration = nil
        filterRows(keeping: nil)
        lastRemote = .distantPast
        reloadLocal()
        tick()
    }
    @objc private func targetChanged() { tick() }
    @objc private func catalogChanged() { if page == .forwarding { reloadLocal() } }
    @objc private func monitorChanged() { if page == .overview && isVisible { reloadLocal() } }
    @objc private func processesChanged() {
        if page == .processes && isVisible { displayProcesses() }
    }
    private func displayProcesses() {
        guard let session = source else { return }
        let snapshot = processes.snapshot(for: session)
        if processRevision != snapshot.revision || rowsSource != session.id || rowsGeneration != session.monitoringGeneration {
            processRevision = snapshot.revision
            rowsSource = session.id; rowsGeneration = session.monitoringGeneration
            processEntries = snapshot.entries.sorted { $0.cpu == $1.cpu ? $0.pid < $1.pid : $0.cpu > $1.cpu }
            rows = processEntries.map { (String($0.pid), [String($0.pid), $0.user, String(format: "%.1f", $0.cpu), MetricFormat.bytes($0.memoryKiB * 1024), $0.command]) }
            filterRows(keeping: selectedKey)
        }
        status.stringValue = session.monitoringEndpointLabel + " · " + (snapshot.error ??
            (snapshot.updatedAt.map { toolText("每 5 秒刷新 · ", "5-second refresh · ") + DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium) }
             ?? session.auxiliaryUnavailableReason ?? toolText("采集中…", "Loading…")))
    }
    private var isVisible: Bool { window?.isVisible == true && window?.isMiniaturized == false && !NSApp.isHidden }
    func tick() {
        defer { updateActions() }
        guard isVisible else {
            processes.release(processConsumer)
            if cancelRemote != nil { jobEpoch = UUID() }
            cancelRemote?()
            cancelRemote = nil
            return
        }
        refreshPicker()
        if page == .themes { theme?.updateFontControls() }
        let live = Set(allSessions.map { $0.1.id.uuidString + $0.1.inputGeneration.uuidString })
        forwarding = forwarding.filter { live.contains($0.key) }
        errorStates = errorStates.filter { live.contains(String($0.key.prefix(72))) }
        let identity = source.map { $0.id.uuidString + $0.monitoringGeneration.uuidString }
        if [.processes, .containers, .forwarding].contains(page), sourceIdentity != identity {
            sourceIdentity = identity
            cancelRemote?()
            cancelRemote = nil
            jobEpoch = UUID()
            lastRemote = .distantPast
            processEntries = []
            containers = []
            rows = []
            filterRows()
        }
        if page == .overview {
            reloadLocal()
        } else if page == .sessions || page == .transfers || page == .forwarding {
            reloadLocal()
        }
        if page == .processes {
            processes.observe(source, consumer: processConsumer)
            displayProcesses()
            return
        }
        processes.release(processConsumer)
        if [.processes, .containers].contains(page), Date().timeIntervalSince(lastRemote) >= 5, cancelRemote == nil,
            mutations[identity ?? ""] == nil
        {
            loadRemote()
        }
    }
    private func launchedForwards(_ session: SSHSession) -> [SSHPortForward] {
        session.lastManualInvocation == nil ? (session.profile.sshOptions?.forwards ?? []) : []
    }
    private func reloadLocal() {
        let oldKey = selectedKey
        switch page {
        case .overview:
            let grouped = Dictionary(
                grouping: allSessions.filter { !$0.1.isAuxiliaryTool },
                by: { $0.1.profile.id.uuidString + $0.1.monitoringEndpointLabel })
            rows = grouped.values.compactMap { group in
                guard let (_, s) = group.first(where: { $0.1.state == .connected }) ?? group.first else { return nil }
                let p = SessionMonitoringService.shared.presentation(for: s)
                let sample = p.sample
                let interface =
                    UserDefaults.standard.string(forKey: "Docklark.NetworkInterface." + s.monitoringEndpointLabel)
                    ?? sample?.defaultInterface
                let network = interface.flatMap { p.networkRates[$0] }
                let primaryDisks = sample?.filesystems.filter { !$0.isAuxiliary } ?? []
                let diskEntry = primaryDisks.max { max($0.usedPercent, $0.inodePercent ?? 0) < max($1.usedPercent, $1.inodePercent ?? 0) }
                let disk = diskEntry?.usedPercent
                let warning =
                    p.isStale || p.collectionError != nil || p.filesystemError != nil || (disk ?? 0) >= 90
                    || primaryDisks.contains(where: { ($0.inodePercent ?? 0) >= 90 })
                let date =
                    p.updatedAt.map { DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium) }
                    ?? "—"
                return (
                    s.id.uuidString,
                    [
                        (warning ? "⚠ " : "") + (sample?.hostname ?? s.displayName) + " · " + s.monitoringEndpointLabel,
                        MetricFormat.percent(p.cpuPercent), MetricFormat.percent(sample?.memoryPercent),
                        diskEntry.map { (($0.inodePercent ?? 0) >= 90 ? MetricFormat.percent($0.inodePercent) + " inode" : MetricFormat.percent($0.usedPercent)) + " · " + $0.mount } ?? "—", MetricFormat.rate(network?.received),
                        MetricFormat.rate(network?.sent),
                        (p.collectionError != nil
                            ? toolText("采集失败", "Collection failed")
                            : p.isStale ? toolText("已过期", "Stale") : s.statusText) + " · " + date,
                        s.profile.group + " · " + String(group.count),
                    ]
                )
            }.sorted { $0.values[0].localizedStandardCompare($1.values[0]) == .orderedAscending }
        case .sessions:
            rows = allSessions.map { w, s in
                (
                    s.id.uuidString,
                    [
                        s.displayName, s.monitoringEndpointLabel, w.window?.title ?? "", s.statusText,
                        s.activity.state.hasUnreadOutput ? "●" : "—",
                    ]
                )
            }
        case .forwarding:
            guard let s = source else {
                rows = []
                break
            }
            rowsSource = s.id
            rowsGeneration = s.inputGeneration
            let configured = s.lastManualInvocation == nil
                ? (store.value.connections.first(where: { $0.id == s.profile.id })?.sshOptions?.forwards ?? [])
                : []
            let launched = launchedForwards(s)
            let identity = s.id.uuidString + s.inputGeneration.uuidString
            let ledger = forwarding[identity] ?? SSHForwardRuntimeState()
            forwardRules = ledger.rules(configured: configured, launched: launched, connected: s.state == .connected)
            rows = forwardRules.map { rule in
                let key = identity + rule.runtimeID
                let running = ledger.isRunning(rule, launched: launched, connected: s.state == .connected)
                let saved = configured.contains { $0.runtimeID == rule.runtimeID }
                return (
                    rule.runtimeID,
                    [
                        rule.name?.isEmpty == false ? rule.name! : rule.kind.title + " :" + String(rule.listenPort),
                        rule.kind.title, "127.0.0.1:\(rule.listenPort)",
                        rule.kind == .dynamic ? "SOCKS" : "\(rule.destinationHost):\(rule.destinationPort)",
                        errorStates[key] ?? (running ? toolText("运行中", "Running") : toolText("已停止", "Stopped")),
                        saved ? (rule.startsAutomatically ? "✓" : "—") : toolText("原连接运行规则", "Original live rule"),
                    ]
                )
            }
        case .transfers: rows = SFTPBrowserCoordinator.shared.transferRows()
        default: break
        }
        filterRows(keeping: oldKey)
        if rows.isEmpty {
            status.stringValue = page.title + " · " + toolText("暂无项目。请连接主机，或选择已有 SSH 会话。", "No entries. Connect a host or select an existing SSH session.")
        } else if [.overview, .sessions, .forwarding, .transfers].contains(page) {
            status.stringValue = toolText("已有会话 · 当前采集目标 · ", "Existing sessions · current collection target · ") + String(rows.count)
        }
        if page == .forwarding, source?.state != .connected {
            status.stringValue =
                source?.auxiliaryUnavailableReason ?? toolText("请选择已连接的 SSH 会话", "Select a connected SSH session")
        }
    }
    private var renderedRows: [(key: String, values: [String])] = []
    private var renderedCardMode = false
    var selectedKey: String? { shownRows.indices.contains(table.selectedRow) ? shownRows[table.selectedRow].key : nil }
    func controlTextDidChange(_ obj: Notification) { filterRows() }
    private func filterRows() { filterRows(keeping: selectedKey) }
    private func filterRows(keeping key: String?) {
        rebuilding = true
        defer { rebuilding = false; updateActions() }
        shownRows = rows.filter {
            search.stringValue.isEmpty
                || $0.values.joined(separator: " ").localizedCaseInsensitiveContains(search.stringValue)
        }
        if let sort = table.sortDescriptors.first, let k = sort.key, let index = Int(k) {
            shownRows.sort { a, b in
                let x = a.values.indices.contains(index) ? a.values[index] : ""
                let y = b.values.indices.contains(index) ? b.values[index] : ""
                if let first = Self.number(x), let second = Self.number(y), first != second {
                    return sort.ascending ? first < second : first > second
                }
                return sort.ascending
                    ? x.localizedStandardCompare(y) == .orderedAscending
                    : x.localizedStandardCompare(y) == .orderedDescending
            }
        }
        let changed = !renderedRows.elementsEqual(shownRows, by: { $0.key == $1.key && $0.values == $1.values })
        let useCards = [.overview, .processes, .containers].contains(page) && !tableMode
        let modeChanged = renderedCardMode != useCards
        renderedRows = shownRows
        renderedCardMode = useCards
        if changed { table.reloadData() }
        let selection = key.flatMap { key in shownRows.firstIndex(where: { $0.key == key }) }
        table.selectRowIndexes(selection.map { IndexSet(integer: $0) } ?? IndexSet(), byExtendingSelection: false)
        if !changed && !modeChanged { return }
        tableScroll.isHidden = useCards
        cardsScroll.isHidden = !useCards
        if useCards {
            cards.arrangedSubviews.forEach {
                cards.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            for row in shownRows {
                let lines: [String]?
                if page == .containers {
                    lines = [row.values[0], row.values[1], row.values[2] + " · CPU / RAM " + row.values[4], row.values[3]]
                } else if page == .processes {
                    lines = ["PID " + row.values[0] + " · " + row.values[1], row.values[4], "CPU " + row.values[2] + "% · RSS " + row.values[3]]
                } else { lines = nil }
                let button = OverviewCardButton(values: row.values, lines: lines) { [weak self] in
                    guard let self else { return }
                    if self.page == .overview {
                        self.table.deselectAll(nil); self.selectedSessionID = UUID(uuidString: row.key); self.showResources()
                    } else if let index = self.shownRows.firstIndex(where: { $0.key == row.key }) {
                        self.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                        self.updateCardSelection(); self.updateActions()
                    }
                }
                button.identifier = .init("Docklark.Tools.Card." + row.key)
                button.state = selectedKey == row.key ? .on : .off
                cards.addArrangedSubview(button)
                button.widthAnchor.constraint(equalTo: cards.widthAnchor).isActive = true
            }
        }
    }
    private func updateCardSelection() {
        for case let button as OverviewCardButton in cards.arrangedSubviews {
            button.state = button.identifier?.rawValue == selectedKey.map { "Docklark.Tools.Card." + $0 } ? .on : .off
            button.needsDisplay = true
        }
    }
    private static func number(_ text: String) -> Double? {
        let parts = text.replacingOccurrences(of: "%", with: "").split(separator: " ")
        guard let first = parts.first, let value = Double(first) else { return nil }
        if parts.count > 1 {
            let unit = String(parts[1]).replacingOccurrences(of: "/s", with: "")
            let power =
                ["B": 0, "bytes": 0, "KB": 1, "KiB": 1, "MB": 2, "MiB": 2, "GB": 3, "GiB": 3, "TB": 4, "TiB": 4][unit]
                ?? 0
            return value * pow(1024, Double(power))
        }
        return value
    }
    func numberOfRows(in tableView: NSTableView) -> Int { shownRows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard shownRows.indices.contains(row), let id = tableColumn?.identifier.rawValue, let col = Int(id),
            shownRows[row].values.indices.contains(col)
        else { return nil }
        let field = label(shownRows[row].values[col], small: true)
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = field.stringValue
        return field
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard shownRows.indices.contains(row) else { return nil }
        let view = NSTableRowView()
        view.identifier = NSUserInterfaceItemIdentifier("Docklark.ToolRow." + shownRows[row].key)
        view.setAccessibilityLabel(shownRows[row].values.first ?? "")
        return view
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        updateCardSelection()
        if !rebuilding { updateActions() }
    }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        filterRows()
    }
    private func selectedSession() -> (SessionWindowController, SSHSession)? {
        if let key = selectedKey, let value = allSessions.first(where: { $0.1.id.uuidString == key }) { return value }
        return source.flatMap { s in allSessions.first { $0.1 === s } }
    }
    private func chooseSelectedHost() { if let (_, s) = selectedSession() { selectedSessionID = s.id } }
    @objc private func openRow() {
        guard selectedKey != nil else { return }
        if page == .processes {
            showProcessDetails()
            return
        }
        if page == .containers {
            showContainerDetails()
            return
        }
        if page == .forwarding {
            if let key = selectedKey, let row = rows.first(where: { $0.key == key }) {
                message(page.title, row.values.joined(separator: "\n"))
            }
            return
        }
        if page == .transfers {
            openFiles()
            return
        }
        guard let (w, s) = selectedSession() else { return }
        w.select(s.id)
        w.window?.makeKeyAndOrderFront(nil)
        w.focusSelected()
    }
    private func showProcessDetails() {
        guard let key = selectedKey, let process = processEntries.first(where: { String($0.pid) == key }) else {
            return
        }
        message(
            "PID " + String(process.pid),
            (source?.monitoringEndpointLabel ?? "") + "\n" + process.user + "\n" + process.command + "\nCPU (ps) "
                + MetricFormat.percent(process.cpu) + " · RSS " + MetricFormat.bytes(process.memoryKiB * 1024) + "\n"
                + toolText("启动标识：", "Start identity: ") + process.start)
    }
    private func showContainerDetails() {
        guard let key = selectedKey, let container = containers.first(where: { $0.id == key }) else { return }
        message(
            container.name,
            (source?.monitoringEndpointLabel ?? "") + "\n" + container.id + "\n" + container.image + "\n"
                + container.state + "\n" + container.ports)
    }
    private func showResources() {
        chooseSelectedHost()
        guard let session = source else { return }
        let inspector = ResourceInspectorController(sessionProvider: { [weak session] in session })
        inspector.onOpenProcesses = { [weak self, weak session] in
            guard let self, let session else { return }
            self.selectSession(session); self.show(.processes)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 720), styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.title = session.displayName + " · " + toolText("SSH 资源", "SSH resources")
        window.contentViewController = inspector
        window.setContentSize(NSSize(width: 440, height: 720))
        window.isReleasedWhenClosed = false
        resources?.close()
        resources = NSWindowController(window: window)
        resources?.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
    private func openFiles() {
        if page == .transfers, let key = selectedKey, let id = UUID(uuidString: key) {
            SFTPBrowserCoordinator.shared.openTransfer(id)
            return
        }
        chooseSelectedHost()
        if let s = source { SFTPBrowserCoordinator.shared.open(s) }
    }
    private func loadRemote() {
        if page == .processes {
            processes.observe(source, consumer: processConsumer)
            if let source { processes.refresh(source) }
            displayProcesses()
            return
        }
        guard let session = source, let target = session.resourceMonitorTarget, !session.isTransferring else {
            rows = []
            filterRows()
            status.stringValue =
                source?.auxiliaryUnavailableReason ?? toolText("请选择已连接的 SSH 会话", "Select a connected SSH session")
            return
        }
        lastRemote = Date()
        let ticket = UUID()
        jobEpoch = ticket
        let generation = session.monitoringGeneration
        let currentPage = page
        status.stringValue = session.monitoringEndpointLabel + toolText(" · 采集中…", " · Loading…")
        cancelRemote = queryRunner(target, RemoteToolCommand.containers, 2 * 1024 * 1024) { [weak self, weak session] result in
            guard let self, self.jobEpoch == ticket, self.source === session,
                  session?.monitoringGeneration == generation, session?.canOpenSFTP == true else { return }
            self.cancelRemote = nil
            do {
                let data = try result.get()
                self.rowsSource = session?.id
                self.rowsGeneration = generation
                self.containers = try RemoteContainer.parse(data)
                let previous = Dictionary(uniqueKeysWithValues: self.rows.filter { $0.values.count > 4 }.map { ($0.key, $0.values[4]) })
                self.rows = self.containers.map { ($0.id, [$0.name, $0.image, $0.state, $0.ports, $0.state == "running" ? previous[$0.id] ?? "—" : "—"]) }
                self.status.stringValue =
                    target.endpointLabel + " · " + String(self.rows.count)
                    + toolText(" 项 · 每 5 秒刷新", " entries · 5-second refresh")
                self.filterRows(keeping: self.selectedKey)
                if currentPage == .containers { self.loadStats(target, ticket: ticket, generation: generation) }
            } catch {
                self.containers = []; self.rows = []; self.filterRows()
                self.status.stringValue = self.failureMessage(error)
            }
        }
    }
    private func loadStats(_ target: RemoteMonitorTarget, ticket: UUID, generation: UUID) {
        guard !containers.isEmpty else { return }
        cancelRemote = queryRunner(target, RemoteToolCommand.containerStats, 1024 * 1024) {
            [weak self] result in
            guard let self, self.jobEpoch == ticket, self.source?.monitoringGeneration == generation else { return }
            self.cancelRemote = nil
            do {
                let statistics = try RemoteContainerStatistic.parse(result.get())
                for value in statistics {
                    if let index = self.rows.firstIndex(where: { $0.key.hasPrefix(value.id) }) {
                        self.rows[index].values[4] = value.cpu + " / " + value.memory
                    }
                }
            } catch {
                for index in self.rows.indices { self.rows[index].values[4] = "—" }
                self.status.stringValue += toolText(" · 容器实时指标不可用：", " · Container metrics unavailable: ") + error.localizedDescription
            }
            self.filterRows(keeping: self.selectedKey)
        }
    }
    private func failureMessage(_ error: Error) -> String {
        if let error = error as? ResourceMonitorError, case .commandFailed(let code) = error {
            switch code {
            case 69: return toolText("未找到远端 Docker CLI。", "Remote Docker CLI was not found.")
            case 77:
                return toolText(
                    "当前目标用户没有访问 Docker 的权限。",
                    "The current target user does not have permission to access Docker.")
            case 79: return toolText("无法连接目标机器的 Docker 服务。", "Cannot connect to the target Docker daemon.")
            case 80: return toolText("目标机器的 Docker 查询失败。", "The target Docker query failed.")
            case 76: return toolText("目标身份已变化；未执行操作，请刷新。", "Target identity changed; no operation performed. Refresh first.")
            case 78:
                return toolText(
                    "当前 Docker CLI 不支持所需格式，容器列表不可用。", "This Docker CLI does not support the required output format.")
            case 66:
                return toolText(
                    "进程已结束或启动标识改变，未发送结束信号。", "Process ended or its start identity changed; no signal was sent.")
            default: break
            }
        }
        return error.localizedDescription
    }
    private func perform(_ command: String, timeout: TimeInterval = 20) {
        guard let s = source, let target = s.resourceMonitorTarget else { return }
        let operation = s.id.uuidString + target.generation.uuidString
        let currentPage = page
        guard mutations[operation] == nil else {
            status.stringValue = toolText("此会话的操作仍在进行中…", "An operation is still running for this session…")
            return
        }
        status.stringValue = target.endpointLabel + toolText(" · 操作进行中…", " · Operation in progress…")
        defer { updateActions() }
        mutations[operation] = RemoteToolExecutor.run(target: target, command: command, timeout: timeout) {
            [weak self, weak s] result in
            guard let self else { return }
            self.mutations.removeValue(forKey: operation)
            defer { self.updateActions() }
            guard s?.monitoringGeneration == target.generation, self.source === s, self.page == currentPage else { return }
            switch result {
            case .success:
                self.lastRemote = .distantPast
                self.tick()
            case .failure(let error): self.status.stringValue = self.failureMessage(error)
            }
        }
    }
    private func terminateProcess() {
        guard let key = selectedKey, let p = processEntries.first(where: { String($0.pid) == key }), let s = source,
            s.id == rowsSource, s.monitoringGeneration == rowsGeneration, s.resourceMonitorTarget != nil, !s.isTransferring
        else { return }
        let expected = s.monitoringGeneration
        guard
            confirm(
                toolText("结束进程？", "Terminate process?"), s.monitoringEndpointLabel + "\nPID \(p.pid) · \(p.command)",
                accept: toolText("发送 SIGTERM", "Send SIGTERM"))
        else { return }
        guard s.monitoringGeneration == expected, source === s, s.resourceMonitorTarget != nil, !s.isTransferring else { return }
        do { perform(try RemoteToolCommand.terminate(p)) } catch { status.stringValue = error.localizedDescription }
    }
    private func containerAction(_ action: String) {
        guard let key = selectedKey, let c = containers.first(where: { $0.id == key }), let s = source,
            s.id == rowsSource, s.monitoringGeneration == rowsGeneration, s.resourceMonitorTarget != nil, !s.isTransferring
        else { return }
        let expected = s.monitoringGeneration
        if ["stop", "restart"].contains(action),
            !confirm(
                toolText("确认容器操作", "Confirm container action"), s.monitoringEndpointLabel + "\n" + c.name + " · " + action,
                accept: action)
        {
            return
        }
        guard s.monitoringGeneration == expected, source === s, s.resourceMonitorTarget != nil, !s.isTransferring else { return }
        if action == "logs" {
            logWindow?.close()
            logWindow = ContainerLogController(session: s, container: c)
            logWindow?.showWindow(nil)
            logWindow?.window?.makeKeyAndOrderFront(nil)
            return
        }
        if action == "shell" {
            guard let w = allSessions.first(where: { $0.1 === s })?.0 else { return }
            do { try w.openAuxiliary(source: s, container: c) } catch {
                status.stringValue = error.localizedDescription
            }
            return
        }
        do { perform(try RemoteToolCommand.container(c.id, action: action), timeout: 45) } catch {
            status.stringValue = error.localizedDescription
        }
    }
    private func toggleForward(_ start: Bool) {
        guard let key = selectedKey, let rule = forwardRules.first(where: { $0.runtimeID == key }), let s = source,
            s.id == rowsSource, s.inputGeneration == rowsGeneration, let target = try? s.prepareConnectionChannel().target, !s.isTransferring
        else { return }
        let operation = s.id.uuidString + target.generation.uuidString
        guard mutations[operation] == nil else { return }
        let runtimeKey = operation + key
        var ledger = forwarding[operation] ?? SSHForwardRuntimeState()
        let running = ledger.isRunning(
            rule, launched: launchedForwards(s), connected: s.state == .connected)
        if running == start && errorStates[runtimeKey] == nil { return }
        ledger.remember(rule)
        forwarding[operation] = ledger
        defer { updateActions() }
        mutations[operation] = RemoteToolExecutor.forwarding(target: target, rule: rule, start: start) {
            [weak self, weak s] result in
            guard let self else { return }
            self.mutations.removeValue(forKey: operation)
            defer { self.updateActions() }
            guard s?.inputGeneration == target.generation else { return }
            switch result {
            case .success:
                self.forwarding[operation]?.record(rule, running: start)
                self.errorStates[runtimeKey] = nil
            case .failure(let error): self.errorStates[runtimeKey] = self.failureMessage(error)
            }
            if self.page == .forwarding { self.reloadLocal() }
        }
    }
    private func editForward(existing: Bool = false) {
        guard source?.lastManualInvocation == nil else {
            status.stringValue = toolText(
                "手动 SSH 的命令行转发不自动导入，请先将目标保存为连接后配置。",
                "Command-line forwards are not imported from manual SSH; save the target as a managed connection first."
            )
            return
        }
        guard let s = source, var profile = store.value.connections.first(where: { $0.id == s.profile.id }) else {
            status.stringValue = toolText("请先保存此连接", "Save this connection first")
            return
        }
        let current = existing ? forwardRules.first(where: { $0.runtimeID == selectedKey }) : nil
        if existing && current == nil { return }
        if let current {
            let identity = s.id.uuidString + s.inputGeneration.uuidString
            let ledger = forwarding[identity] ?? SSHForwardRuntimeState()
            if ledger.isRunning(
                current, launched: launchedForwards(s), connected: s.state == .connected)
            {
                message(
                    toolText("请先停止运行规则", "Stop this rule first"),
                    toolText(
                        "停止后再修改，避免丢失运行中的转发目标。",
                        "Stop it before editing so the running forwarding target remains identifiable."))
                return
            }
        }
        let name = NSTextField(string: current?.name ?? "")
        let listen = NSTextField(string: String(current?.listenPort ?? 8080))
        let destination = NSTextField(string: current?.destinationHost ?? "127.0.0.1")
        let port = NSTextField(string: String(current?.destinationPort ?? 80))
        let kind = ToolPopUpButton()
        kind.addItems(withTitles: SSHPortForward.Kind.allCases.map(\.title))
        kind.selectItem(at: SSHPortForward.Kind.allCases.firstIndex(of: current?.kind ?? .local) ?? 0)
        let auto = ToolHoverButton(
            checkboxWithTitle: toolText("随会话启动（下次连接生效）", "Auto-start with session (next connection)"), target: nil,
            action: nil)
        auto.state = current?.startsAutomatically == false ? .off : .on
        let form = NSGridView(views: [
            [label(toolText("名称", "Name")), name], [label(toolText("类型", "Type")), kind],
            [label(toolText("监听端口", "Listen port")), listen],
            [label(toolText("目标主机", "Destination host")), destination],
            [label(toolText("目标端口", "Destination port")), port], [label(""), auto],
        ])
        form.columnSpacing = 12
        form.rowSpacing = 10
        form.yPlacement = .center
        form.column(at: 0).xPlacement = .trailing
        form.column(at: 0).width = max(80, (0..<form.numberOfRows).map {
            form.cell(atColumnIndex: 0, rowIndex: $0).contentView?.fittingSize.width ?? 0
        }.max() ?? 0)
        form.column(at: 1).xPlacement = .fill
        form.column(at: 1).width = max(340, auto.fittingSize.width)
        form.cell(atColumnIndex: 1, rowIndex: 5).xPlacement = .leading
        // NSAlert reserves accessory space from its frame, not the grid's fitting size.
        form.setFrameSize(form.fittingSize)
        let alert = NSAlert()
        alert.messageText = toolText("转发规则", "Forwarding rule")
        alert.informativeText = s.endpointLabel
        alert.accessoryView = form
        alert.addButton(withTitle: toolText("保存", "Save"))
        alert.addButton(withTitle: toolText("取消", "Cancel"))
        alert.window.initialFirstResponder = name
        guard runForwardEditor(alert) == .alertFirstButtonReturn else { return }
        do {
            guard let localPort = Int(listen.stringValue), let remotePort = Int(port.stringValue) else {
                throw ConfigurationError(toolText("无效端口", "Invalid port"))
            }
            var rule = SSHPortForward(
                kind: SSHPortForward.Kind.allCases[kind.indexOfSelectedItem], listenPort: localPort,
                destinationHost: destination.stringValue, destinationPort: remotePort)
            rule.id = current?.id ?? UUID()
            rule.name =
                name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name.stringValue
            rule.startWithSession = auto.state == .on
            var options = profile.sshOptions ?? ConnectionOptions()
            var rules = options.forwards ?? []
            if let current, let index = rules.firstIndex(where: { $0.runtimeID == current.runtimeID }) {
                rules[index] = rule
            } else {
                rules.append(rule)
            }
            options.forwards = rules
            try options.validate()
            profile.sshOptions = options
            _ = store.upsert(profile)
            reloadLocal()
        } catch { message(toolText("规则未保存", "Rule not saved"), error.localizedDescription) }
    }
    private func exportOutput() {
        guard let (_, s) = selectedSession() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Docklark-session.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try s.terminal.getBufferAsData(kind: .active, encoding: .utf8).write(to: url, options: .atomic) } catch {
            status.stringValue = error.localizedDescription
        }
    }
    func windowWillClose(_ notification: Notification) {
        processes.release(processConsumer)
        timer?.invalidate()
        timer = nil
        cancelRemote?()
        cancelRemote = nil
        jobEpoch = UUID()
    }
}

@MainActor
final class ContainerLogController: NSWindowController, NSWindowDelegate {
    private weak var session: SSHSession?
    private let generation: UUID
    private let container: RemoteContainer
    private let text = NSTextView()
    private let follow = ToolHoverButton(
        checkboxWithTitle: toolText("跟随（末尾 200 行）", "Follow (last 200 lines)"), target: nil, action: nil)
    private var timer: Timer?
    private var cancel: (() -> Void)?
    private var open = true
    init(session: SSHSession, container: RemoteContainer) {
        self.session = session
        generation = session.monitoringGeneration
        self.container = container
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 580), styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = session.monitoringEndpointLabel + " · " + container.name
        text.isEditable = false
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        let scroll = NSScrollView()
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        let refresh = ToolActionButton(toolText("刷新", "Refresh")) { [weak self] in self?.load() }
        follow.state = .on
        let controls = NSStackView(views: [follow, refresh])
        controls.spacing = 10
        let stack = NSStackView(views: [controls, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        pin(stack, to: window.contentView!, inset: 12)
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if self?.follow.state == .on { self?.load() } }
        }
        load()
    }
    required init?(coder: NSCoder) { fatalError("Use init(session:container:)") }
    private func load() {
        guard open, window?.isVisible == true, window?.isMiniaturized == false, !NSApp.isHidden else {
            cancel?()
            cancel = nil
            return
        }
        guard let s = session, s.monitoringGeneration == generation, let target = s.resourceMonitorTarget else {
            cancel?()
            cancel = nil
            text.string = toolText("原 SSH 会话已结束或重连。", "Source SSH session ended or reconnected.")
            return
        }
        guard cancel == nil else { return }
        guard let command = try? RemoteToolCommand.container(container.id, action: "logs") else { return }
        cancel = RemoteToolExecutor.run(target: target, command: command, maximumBytes: 1024 * 1024) {
            [weak self, weak s] result in
            guard let self, self.open, s?.monitoringGeneration == self.generation else { return }
            self.cancel = nil
            switch result {
            case .success(let data): self.text.string = String(decoding: data, as: UTF8.self)
            case .failure(let error): self.text.string = error.localizedDescription
            }
            if self.follow.state == .on { self.text.scrollToEndOfDocument(nil) }
        }
    }
    func windowWillClose(_ notification: Notification) {
        open = false
        timer?.invalidate()
        timer = nil
        cancel?()
        cancel = nil
    }
}
