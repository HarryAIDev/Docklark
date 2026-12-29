import AppKit
import SessionCore
import UserNotifications

@MainActor
final class WorkbenchSettingsController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    private static var controllers: [URL: WorkbenchSettingsController] = [:]
    static func show(workspace: SessionWindowController) {
        let key = workspace.store.file.url
        let controller = controllers[key] ?? WorkbenchSettingsController(catalog: workspace.store)
        controllers[key] = controller; controller.workspace = workspace
        controller.sessionID = workspace.selected?.id; controller.reload()
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }
    private enum Page: Int, CaseIterable {
        case highlights, alerts, workflows, logs, connection, settings
        var title: String {
            switch self {
            case .highlights: toolText("高亮规则", "Highlights")
            case .alerts: toolText("输出提醒", "Output alerts")
            case .workflows: toolText("步骤流程", "Workflows")
            case .logs: toolText("会话日志", "Transcripts")
            case .connection: toolText("连接行为", "Connection behavior")
            case .settings: toolText("界面与输入", "Interface & input")
            }
        }
    }
    private let catalog: CatalogStore
    private let codexControl: CodexControlIntegration
    private let configuration: WorkbenchStore
    private let sessionProvider: (() -> SSHSession?)?
    private weak var workspace: SessionWindowController?
    private var sessionID: UUID?
    private let pages = NSSegmentedControl()
    private let search = NSSearchField()
    private let sessionPicker = NSPopUpButton()
    private let endpoint = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let table = NSTableView()
    private let preview = NSTextView()
    private let actions = NSStackView()
    private var rows: [(UUID, String, String)] = []
    private var logFiles: [UUID: URL] = [:]
    private var logTokens: [URL: UUID] = [:]
    private var readTask: Task<Void, Never>?
    private var loadedLogID: UUID?
    private var refreshTimer: Timer?
    private var actionSignature = ""
    private var pickerSignature = ""
    private var reloading = false
    private var page: Page { Page(rawValue: pages.selectedSegment) ?? .highlights }
    private var session: SSHSession? { sessionProvider?() ?? allSessions.first { $0.id == sessionID } }
    private var allSessions: [SSHSession] { SessionMoveCoordinator.shared.registeredWorkspaces.filter { $0.store === catalog }.flatMap(\.sessions) }
    private var selectedID: UUID? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].0 : nil }
    init(catalog: CatalogStore, codexControl: CodexControlIntegration = .shared, sessionProvider: (() -> SSHSession?)? = nil) {
        self.codexControl = codexControl
        self.catalog = catalog; self.sessionProvider = sessionProvider; configuration = WorkbenchStore.forCatalog(catalog)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 720), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window); window.title = toolText("工作台设置与自动化", "Workbench settings & automation"); window.isReleasedWhenClosed = false; window.delegate = self
        window.minSize = NSSize(width: 760, height: 500)
        pages.segmentCount = Page.allCases.count; pages.trackingMode = .selectOne; pages.selectedSegment = 0
        for page in Page.allCases { pages.setLabel(page.title, forSegment: page.rawValue) }
        pages.identifier = .init("Docklark.Workbench.Pages")
        pages.target = self; pages.action = #selector(pageChanged)
        search.placeholderString = toolText("搜索当前页面", "Search this page"); search.delegate = self
        sessionPicker.target = self; sessionPicker.action = #selector(sessionChanged); sessionPicker.setAccessibilityLabel(toolText("操作所属会话", "Target session"))
        endpoint.font = .monospacedSystemFont(ofSize: 12, weight: .regular); endpoint.isSelectable = true
        status.font = .systemFont(ofSize: 12); status.textColor = .secondaryLabelColor
        let header = NSStackView(views: [search, sessionPicker]); header.spacing = 12; header.detachesHiddenViews = true
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let column = NSTableColumn(identifier: .init("name")); column.title = toolText("名称", "Name"); table.addTableColumn(column)
        table.delegate = self; table.dataSource = self; table.rowHeight = 32; table.style = .inset
        table.target = self; table.doubleAction = #selector(edit)
        table.setAccessibilityLabel(toolText("规则、流程或日志列表", "Rules, workflows or transcripts"))
        let list = NSScrollView(); list.documentView = table; list.hasVerticalScroller = true
        preview.isEditable = false; preview.isSelectable = true; preview.isRichText = false
        preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular); preview.isVerticallyResizable = true
        preview.autoresizingMask = .width; preview.textContainer?.widthTracksTextView = true; preview.usesFindPanel = true
        let detail = NSScrollView(); detail.documentView = preview; detail.hasVerticalScroller = true
        let split = NSSplitView(); split.isVertical = true; split.dividerStyle = .thin; split.addArrangedSubview(list); split.addArrangedSubview(detail)
        list.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        list.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        actions.spacing = 6
        let root = NSStackView(views: [pages, header, endpoint, actions, split, status]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 12
        pin(root, to: window.contentView!, inset: 20)
        for view in [pages, header, endpoint, actions, split, status] { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        split.setContentHuggingPriority(.defaultLow, for: .vertical)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: WorkbenchStore.changed, object: configuration)
        NotificationCenter.default.addObserver(self, selector: #selector(catalogChanged), name: CatalogStore.changed, object: catalog)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionContextChanged), name: SSHSession.lifecycleChanged, object: nil)
        window.center(); reload()
    }
    required init?(coder: NSCoder) { fatalError("Use init(catalog:)") }
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender); refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateStatus() } }
    }
    func windowWillClose(_ notification: Notification) { refreshTimer?.invalidate(); refreshTimer = nil; readTask?.cancel() }
    @objc private func sessionChanged() { sessionID = sessionPicker.selectedItem?.representedObject as? UUID; reload() }
    @objc private func pageChanged() { search.stringValue = ""; table.deselectAll(nil); reload() }
    func controlTextDidChange(_ obj: Notification) { reload() }
    @objc private func catalogChanged() {
        if page == .connection { reload() }
        else { updateContextLabel(); buildActions(); updateStatus() }
    }
    @objc private func sessionContextChanged() { updateStatus() }
    private func refreshPicker() {
        var sessions = allSessions
        if let provided = sessionProvider?(), !sessions.contains(where: { $0.id == provided.id }) { sessions.append(provided) }
        let selected = sessionProvider?()?.id ?? sessionID
        let signature = (sessions.map { $0.id.uuidString + $0.displayName + $0.state.indicator }
            + [selected?.uuidString ?? ""]).joined(separator: "\n")
        guard signature != pickerSignature || sessionPicker.numberOfItems == 0 else { return }
        pickerSignature = signature
        sessionPicker.removeAllItems()
        sessionPicker.addItem(withTitle: toolText("选择会话…", "Choose session…"))
        for item in sessions { sessionPicker.addItem(withTitle: item.displayName + " · " + item.state.indicator); sessionPicker.lastItem?.representedObject = item.id }
        if let selected {
            if let item = sessionPicker.itemArray.first(where: { $0.representedObject as? UUID == selected }) { sessionPicker.select(item) }
            else {
                sessionPicker.addItem(withTitle: toolText("所选会话已关闭，请重新选择", "Selected session closed; choose another session"))
                sessionPicker.lastItem?.representedObject = selected; sessionPicker.lastItem?.isEnabled = false
                sessionPicker.selectItem(at: sessionPicker.numberOfItems - 1)
            }
        }
    }
    @objc private func reload() {
        let old = selectedID
        reloading = true
        refreshPicker()
        sessionPicker.isHidden = page == .connection || page == .settings
        switch page {
        case .highlights: rows = configuration.value.highlightSets.map { ($0.id, $0.name, $0.rules.map { $0.name + " · " + $0.pattern }.joined(separator: "\n")) }
        case .alerts: rows = configuration.value.alerts.map { ($0.id, ($0.enabled ? "✓ " : "") + $0.name, $0.pattern + "\n" + toolText("冷却：", "Cooldown: ") + String(Int($0.cooldown)) + "s") }
        case .workflows: rows = configuration.value.workflows.map { workflow in (workflow.id, workflow.name, workflow.steps.enumerated().map { "\($0.offset + 1). " + WorkbenchEditors.title($0.element.kind) + " (\(Int($0.element.timeout))s)\n" + $0.element.text }.joined(separator: "\n\n")) }
        case .logs: loadLogRows()
        case .connection:
            rows = catalog.value.connections.map { ($0.id, $0.name, "\($0.username)@\($0.host):\($0.port)\n" + ConnectionFolder.displayPath($0.group)) }
        case .settings:
            rows = [(UUID(), toolText("推荐工具栏", "Recommended toolbar"), toolText("应用紧凑工具栏并显示常用入口。", "Use a compact toolbar with common actions.")),
                    (UUID(), toolText("智能体标签控制", "Agent tab control"), codexControl.startupError ?? toolText("安装 docklark-cli 和 docklark 技能，供 Codex、Antigravity、Orca 等使用。当前用户下能运行 CLI 的程序可读取和操作已打开的终端。右键标签可结束控制。", "Installs docklark-cli and the docklark skill for Codex, Antigravity, Orca and others. Programs running the CLI as this user can read and control open terminals. End control from the tab menu.")),
                    (UUID(), toolText("终端键位", "Terminal keys"), toolText("可视化录入按键、发送文本或应用动作。", "Record keys and choose text or application actions.")),
                    (UUID(), toolText("显示与布局", "Display & layout"), toolText("收藏、工具栏、标签、监控、快捷命令和输入框均可独立显示。", "Control the visibility of favorites, toolbar, tabs, monitoring, quick commands and composer."))]
        }
        let query = search.stringValue
        rows = rows.filter { query.isEmpty || ($0.1 + "\n" + $0.2).localizedCaseInsensitiveContains(query) }
        table.reloadData(); if let old, let index = rows.firstIndex(where: { $0.0 == old }) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        else { table.selectRowIndexes(old == nil && !rows.isEmpty ? IndexSet(integer: 0) : IndexSet(), byExtendingSelection: false) }
        reloading = false
        buildActions(); updatePreview(); updateStatus()
    }
    private func loadLogRows() {
        logFiles = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: configuration.transcriptDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey])) ?? []
        rows = files.filter { $0.pathExtension == "log" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            let id = logTokens[url] ?? UUID(); logTokens[url] = id; logFiles[id] = url
            let sessionName = allSessions.first { url.lastPathComponent.hasPrefix($0.id.uuidString) }?.displayName
            return (id, sessionName.map { $0 + " · " + url.lastPathComponent } ?? url.lastPathComponent, url.lastPathComponent)
        }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { label(rows[row].1) }
    func tableViewSelectionDidChange(_ notification: Notification) { if !reloading { updatePreview(); buildActions() } }
    private func updatePreview() {
        readTask?.cancel()
        loadedLogID = nil
        updateContextLabel()
        guard rows.indices.contains(table.selectedRow) else {
            switch page {
            case .logs: preview.string = toolText("暂无会话日志。选择已连接会话后点击“开始／恢复”；记录后可刷新、查找和导出。", "No transcripts. Select a connected session and choose Start / resume, then refresh, find or export the recording.")
            case .connection: preview.string = toolText("没有匹配的已保存连接。请在连接管理中新建连接或调整搜索词。", "No matching saved connections. Add a connection in Connection Manager or change the search.")
            case .settings: preview.string = toolText("没有匹配的设置。请调整搜索词。", "No matching settings. Change the search.")
            default: preview.string = toolText("暂无项目。使用“新建”添加规则或流程。", "No entries. Use New to add rules or workflows.")
            }
            return
        }
        let row = rows[table.selectedRow]; preview.string = row.2
        if page == .logs, let url = logFiles[row.0] {
            readTask = Task { [weak self] in
                let task = Task.detached(priority: .utility) { () -> String? in
                    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                    defer { try? handle.close() }
                    do { return String(decoding: try handle.read(upToCount: 10 * 1024 * 1024) ?? Data(), as: UTF8.self) }
                    catch { return nil }
                }
                let text = await task.value
                guard !Task.isCancelled, let self, page == .logs, selectedID == row.0 else { return }
                preview.string = text ?? toolText("无法加载此日志。请检查文件权限后刷新。", "Cannot load this transcript. Check permissions and refresh.")
                loadedLogID = text == nil ? nil : row.0; buildActions()
            }
        }
    }
    private func updateContextLabel() {
        if page == .connection {
            if let profile = catalog.value.connections.first(where: { $0.id == selectedID }) {
                endpoint.stringValue = toolText("已保存连接：", "Saved connection: ") + profile.name + " · \(profile.username)@\(profile.host):\(profile.port)"
            } else { endpoint.stringValue = toolText("请选择要编辑的已保存连接。", "Select the saved connection to edit.") }
        } else if page == .settings {
            endpoint.stringValue = toolText("界面与终端键位设置保存在本机。", "Interface and terminal key settings are saved on this Mac.")
        } else {
            endpoint.stringValue = session.map { toolText("SSH 入口／受管目标：", "SSH entry / managed target: ") + $0.monitoringEndpointLabel } ?? toolText("未选择会话。规则和流程仍可编辑；连接后可运行。", "No session selected. Edit rules and workflows here; connect before running.")
        }
    }
    private func buildActions() {
        actions.arrangedSubviews.forEach { actions.removeArrangedSubview($0); $0.removeFromSuperview() }
        func add(_ title: String, enabled: Bool = true, _ body: @escaping () -> Void) {
            let button = ActionButton(title, action: body); button.isEnabled = enabled; actions.addArrangedSubview(button)
        }
        switch page {
        case .highlights, .alerts, .workflows:
            add(toolText("新建", "New")) { [weak self] in self?.editSelected(new: true) }
            add(toolText("编辑", "Edit"), enabled: selectedID != nil) { [weak self] in self?.editSelected(new: false) }
            add(toolText("删除", "Delete"), enabled: selectedID != nil) { [weak self] in self?.removeSelected() }
            if page == .highlights {
                add(toolText("设为全局", "Use globally"), enabled: selectedID != nil) { [weak self] in guard let self, let id = selectedID else { return }; configuration.modify { $0.defaultHighlightSetID = id } }
                add(toolText("用于此会话", "Use for session"), enabled: selectedID != nil && session != nil) { [weak self] in guard let self, let id = selectedID else { return }; session?.workbench?.temporaryHighlightID = id; session?.workbench?.settingsChanged() }
                add(toolText("用于连接", "Use for connection"), enabled: selectedID != nil && session.map { source in catalog.value.connections.contains { $0.id == source.profile.id } } == true) { [weak self] in self?.applySetToConnection() }
                add(toolText("清除全局", "Clear global"), enabled: configuration.value.defaultHighlightSetID != nil) { [weak self] in self?.configuration.modify { $0.defaultHighlightSetID = nil } }
            } else if page == .alerts {
                add(toolText("启用／停用", "Enable / disable"), enabled: selectedID != nil) { [weak self] in guard let self, let id = selectedID else { return }; configuration.modify { value in if let index = value.alerts.firstIndex(where: { $0.id == id }) { value.alerts[index].enabled.toggle() } } }
                let notifying = configuration.value.alerts.first { $0.id == selectedID }?.notify == true
                add(notifying ? toolText("关闭系统通知", "Disable notification") : toolText("启用系统通知…", "Enable notification…"), enabled: selectedID != nil) { [weak self] in self?.enableNotification() }
            } else {
                add(toolText("运行", "Run"), enabled: selectedID != nil && session?.state == .connected && session?.canSendCommands == true) { [weak self] in self?.runWorkflow(singleStep: false) }
                add(toolText("单步", "Step"), enabled: selectedID != nil && session?.state == .connected && session?.canSendCommands == true) { [weak self] in self?.runWorkflow(singleStep: true) }
                add(toolText("继续", "Continue"), enabled: session?.workbench?.execution?.state == .paused) { [weak self] in self?.session?.workbench?.continueWorkflow(singleStep: false) }
                let runActive: Bool = switch session?.workbench?.execution?.state {
                case .running?, .waiting?, .paused?: true
                default: false
                }
                add(toolText("停止", "Stop"), enabled: runActive) { [weak self] in self?.session?.workbench?.stopWorkflow() }
            }
        case .logs:
            let available = session?.state == .connected
            add(toolText("开始／恢复", "Start / resume"), enabled: available) { [weak self] in self?.session?.workbench?.startLogging(); self?.reload() }
            add(toolText("暂停", "Pause"), enabled: session?.workbench?.logActive == true) { [weak self] in self?.session?.workbench?.pauseLogging(); self?.updateStatus() }
            add(toolText("停止", "Stop"), enabled: session?.workbench?.logActive == true) { [weak self] in self?.session?.workbench?.stopLogging(); self?.reload() }
            add(toolText("刷新", "Refresh")) { [weak self] in self?.reload() }
            add(toolText("查找／时间定位", "Find / time"), enabled: selectedID != nil && loadedLogID == selectedID) { [weak self] in self?.findLogText() }
            add(toolText("导出…", "Export…"), enabled: selectedID != nil && loadedLogID == selectedID) { [weak self] in self?.exportLog() }
        case .connection: add(toolText("编辑连接行为…", "Edit connection behavior…"), enabled: selectedID != nil) { [weak self] in self?.editConnectionBehavior() }
        case .settings:
            let control = NSButton(checkboxWithTitle: toolText("智能体标签控制", "Agent tab control"), target: self, action: #selector(toggleCodexControl(_:)))
            control.identifier = .init("Docklark.Workbench.CodexTabControl")
            control.state = codexControl.enabled ? .on : .off
            actions.addArrangedSubview(control)
            add(toolText("应用推荐布局", "Apply recommended layout")) { [weak self] in
                UserDefaults.standard.set(true, forKey: "Docklark.CompactToolbar")
                NotificationCenter.default.post(name: .init("Docklark.ToolbarModeChanged"), object: nil)
                self?.workspace?.viewPreferences.restoreDefaults()
            }
            add(toolText("编辑终端键位…", "Edit terminal keys…"), enabled: session != nil) { [weak self] in self?.session?.terminal.showKeyMappingEditor() }
            add(toolText("显示项目…", "Visible rows…")) { [weak self] in guard let self, let workspace else { return }; workspace.viewPreferences.visibilityMenu().popUp(positioning: nil, at: .zero, in: actions) }
        }
    }
    @objc private func edit() { editSelected(new: false) }
    @objc private func toggleCodexControl(_ sender: NSButton) {
        do { try codexControl.setEnabled(sender.state == .on) }
        catch { message(toolText("无法开启智能体标签控制", "Could not enable agent tab control"), error.localizedDescription) }
        reload()
    }
    private func editSelected(new: Bool) {
        let id = new ? nil : selectedID
        switch page {
        case .highlights:
            if let value = WorkbenchEditors.highlightSet(configuration.value.highlightSets.first { $0.id == id }) {
                configuration.modify { state in if let index = state.highlightSets.firstIndex(where: { $0.id == value.id }) { state.highlightSets[index] = value } else { state.highlightSets.append(value) } }
            }
        case .alerts:
            let original = configuration.value.alerts.first { $0.id == id } ?? TerminalTextRule(name: "ERROR", pattern: "ERROR")
            if let value = TextRuleEditor(original, alert: true).run() { configuration.modify { state in if let index = state.alerts.firstIndex(where: { $0.id == value.id }) { state.alerts[index] = value } else { state.alerts.append(value) } } }
        case .workflows:
            if let value = WorkbenchEditors.workflow(configuration.value.workflows.first { $0.id == id }) {
                configuration.modify { state in if let index = state.workflows.firstIndex(where: { $0.id == value.id }) { state.workflows[index] = value } else { state.workflows.append(value) } }
            }
        case .connection: editConnectionBehavior()
        default: break
        }
    }
    private func removeSelected() {
        guard let id = selectedID, confirm(toolText("删除所选项目？", "Delete selected item?"), rows[table.selectedRow].1, accept: toolText("删除", "Delete")) else { return }
        configuration.modify { value in
            switch page {
            case .highlights: value.highlightSets.removeAll { $0.id == id }; if value.defaultHighlightSetID == id { value.defaultHighlightSetID = nil }
            case .alerts: value.alerts.removeAll { $0.id == id }
            case .workflows: value.workflows.removeAll { $0.id == id }
            default: break
            }
        }
    }
    private func applySetToConnection() {
        guard let session, let id = selectedID else { return }
        catalog.modify { value in
            guard let index = value.connections.firstIndex(where: { $0.id == session.profile.id }) else { return }
            var settings = value.connections[index].workbench ?? ConnectionWorkbenchSettings(); settings.highlightSetID = id; value.connections[index].workbench = settings
        }
    }
    private func enableNotification() {
        guard let id = selectedID else { return }
        if configuration.value.alerts.first(where: { $0.id == id })?.notify == true {
            configuration.modify { value in if let index = value.alerts.firstIndex(where: { $0.id == id }) { value.alerts[index].notify = false } }
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] allowed, _ in
            Task { @MainActor in self?.configuration.modify { value in if let index = value.alerts.firstIndex(where: { $0.id == id }) { value.alerts[index].notify = allowed } } }
        }
    }
    private func runWorkflow(singleStep: Bool) {
        guard let id = selectedID, let workflow = configuration.value.workflows.first(where: { $0.id == id }), let session else { return }
        if singleStep, session.workbench?.execution?.state == .paused, session.workbench?.execution?.workflow.id == workflow.id { session.workbench?.continueWorkflow(singleStep: true); return }
        guard confirm(toolText("运行流程", "Run workflow"), session.endpointLabel + "\n\n" + workflow.name + "\n" + rows[table.selectedRow].2, accept: toolText("开始", "Start")) else { return }
        session.workbench?.run(workflow, singleStep: singleStep); updateStatus()
    }
    func updateStatus() {
        refreshPicker()
        updateContextLabel()
        var text = configuration.error ?? session?.workbench?.status ?? ""
        if let runtime = session?.workbench {
            if runtime.logActive { text += runtime.logPaused ? toolText(" · 记录暂停", " · recording paused") : toolText(" · 正在记录", " · recording") }
            if let run = runtime.execution {
                text += " · " + run.workflow.name + " · \(min(run.index + 1, run.workflow.steps.count))/\(run.workflow.steps.count) · "
                switch run.state {
                case .waiting: text += toolText("等待：", "Waiting: ") + (run.step?.text ?? "")
                case .paused: text += toolText("已暂停", "Paused")
                case .completed: text += toolText("已完成", "Completed")
                case .stopped(let reason): text += reason
                default: text += toolText("运行中", "Running")
                }
                if let step = run.step, run.state == .waiting { text += " · \(Int(ProcessInfo.processInfo.systemUptime - run.startedAt))/\(Int(step.timeout))s" }
            }
        }
        status.stringValue = text.isEmpty ? toolText("配置仅保存在本机；流程绑定单一会话。", "Settings stay on this Mac; workflows target one session.") : text
        let signature = "\(page)|\(selectedID?.uuidString ?? "")|\(session?.id.uuidString ?? "")|\(session?.inputGeneration.uuidString ?? "")|\(String(describing: session?.state))|\(session?.canSendCommands == true)|\(String(describing: session?.workbench?.execution?.state))|\(session?.workbench?.logActive == true)|\(session?.workbench?.logPaused == true)"
        if signature != actionSignature { actionSignature = signature; buildActions() }
    }
    private func findLogText() {
        let form = WorkbenchForm(title: toolText("查找日志或时间", "Find text or timestamp"), size: NSSize(width: 620, height: 380))
        let query = NSTextField(); form.addRow(toolText("文本／时间", "Text / time"), query)
        form.validate = { guard !query.stringValue.isEmpty else { throw ConfigurationError("请输入文本 / Enter text") } }
        guard form.run() else { return }
        let range = (preview.string as NSString).range(of: query.stringValue, options: [.caseInsensitive])
        if range.location != NSNotFound { preview.setSelectedRange(range); preview.scrollRangeToVisible(range); window?.makeFirstResponder(preview) }
        else { status.stringValue = toolText("未找到匹配", "No match") }
    }
    private func exportLog() {
        guard let id = selectedID, loadedLogID == id, let url = logFiles[id] else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = url.lastPathComponent
        guard panel.runModal() == .OK, let destination = panel.url, destination.standardizedFileURL != url.standardizedFileURL else { return }
        do { try Data(preview.string.utf8).write(to: destination, options: [.atomic]); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path) } catch { status.stringValue = error.localizedDescription }
    }
    private func editConnectionBehavior() {
        guard let id = selectedID, let profile = catalog.value.connections.first(where: { $0.id == id }) else { return }
        ConnectionBehaviorEditor.edit(profile, catalog: catalog, configuration: configuration); reload()
    }
}
