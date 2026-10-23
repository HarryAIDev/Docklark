import AppKit
import SessionCore

@MainActor
final class CommandHistoryStore {
    static let shared = CommandHistoryStore()
    static let changed = Notification.Name("Docklark.CommandHistoryChanged")
    private(set) var value = CommandHistory()
    func record(_ text: String, targets: [String], dangerous: Bool, allowed: Bool) {
        value.record(text, targets: targets, dangerous: dangerous, allowed: allowed)
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    func remove(_ id: UUID) { value.remove(id); NotificationCenter.default.post(name: Self.changed, object: self) }
    func clear() { value.clear(); NotificationCenter.default.post(name: Self.changed, object: self) }
}

@MainActor
final class CommandAssistController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSPopoverDelegate {
    enum Mode { case history, completion }
    enum Choice {
        case history(CommandHistoryEntry), command(QuickCommand), path(String, String)
        var title: String {
            switch self {
            case .history(let entry): String(entry.text.prefix(240)).replacingOccurrences(of: "\n", with: " ↵ ")
            case .command(let command): command.name
            case .path(let name, _): name
            }
        }
    }
    private weak var owner: WorkspaceCommandController?
    private let history: CommandHistoryStore
    let search = NSSearchField()
    let table = NSTableView()
    let status = NSTextField(wrappingLabelWithString: "")
    private let heading = NSTextField(labelWithString: "")
    private let source = NSSegmentedControl(labels: [toolText("命令", "Commands"), toolText("远端路径", "Remote paths")], trackingMode: .selectOne, target: nil, action: nil)
    private let popover = NSPopover()
    private var mode: Mode = .history
    private(set) var choices: [Choice] = []
    private var plan: CommandDeliveryPlan?
    private var draft = ""
    private var selection = NSRange(location: 0, length: 0)
    private var pathContext: ShellPathCompletionContext?
    private var token: SFTPCancellation?
    private var task: Task<Void, Never>?
    private var epoch = UUID()
    private var confirmedTargets = Set<String>()
    private var saveButton: NSButton?
    private var insertButton: NSButton?
    private var removeButton: NSButton?
    private var clearButton: NSButton?
    private var readButton: NSButton?
    private weak var pendingPathSession: SSHSession?
    private weak var pendingAnchor: NSView?
    private var pendingMode: Mode?
    var approvePathTarget: ((SSHSession) -> Bool)?
    var isShown: Bool { popover.isShown }
    init(owner: WorkspaceCommandController, history: CommandHistoryStore) {
        self.owner = owner; self.history = history
        super.init(nibName: nil, bundle: nil)
        view = ToolPanelSurface(frame: NSRect(x: 0, y: 0, width: 660, height: 390))
        search.placeholderString = toolText("搜索命令、名称或主机", "Search commands, names or hosts")
        // NSSearchField sends its action while typing; Return selection belongs to the field-editor delegate.
        search.delegate = self; search.target = nil; search.action = nil
        search.identifier = .init("Docklark.CommandAssist.Search")
        source.selectedSegment = 0; source.target = self; source.action = #selector(sourceChanged)
        source.setAccessibilityLabel(toolText("补全来源", "Completion source"))
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = table
        table.delegate = self; table.dataSource = self; table.headerView = nil; table.rowHeight = 38
        table.usesAlternatingRowBackgroundColors = true; table.target = self; table.doubleAction = #selector(insertSelection)
        table.identifier = .init("Docklark.CommandAssist.Results")
        let column = NSTableColumn(identifier: .init("suggestion")); column.width = 620; table.addTableColumn(column)
        status.font = .systemFont(ofSize: 11); status.maximumNumberOfLines = 3
        let insert = ActionButton(toolText("填入草稿", "Insert into draft")) { [weak self] in self?.insertSelection() }
        insert.identifier = .init("Docklark.CommandAssist.Insert")
        insertButton = insert
        let save = ActionButton(toolText("存为快捷命令…", "Save as quick command…")) { [weak self] in
            guard let self, case .history(let entry) = self.selected else { return }
            self.close(); self.owner?.saveHistoryAsQuickCommand(entry)
        }
        let remove = ActionButton(toolText("删除记录", "Remove entry")) { [weak self] in
            guard let self, case .history(let entry) = self.selected else { return }; self.history.remove(entry.id)
        }
        let clear = ActionButton(toolText("清空历史", "Clear history")) { [weak self] in self?.history.clear() }
        let read = ActionButton(toolText("确认目标并读取目录", "Confirm host and read directory")) { [weak self] in
            guard let self, let session = self.pendingPathSession, self.contextIsCurrent else { return }
            self.confirmedTargets.insert(session.id.uuidString + session.inputGeneration.uuidString); self.reload()
        }
        read.identifier = .init("Docklark.CommandAssist.ReadPaths"); readButton = read; read.isHidden = true
        saveButton = save; removeButton = remove; clearButton = clear
        let actions = NSStackView(views: [save, remove, clear, NSView(), insert]); actions.spacing = 6
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let root = NSStackView(views: [heading, source, search, scroll, status, read, actions]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 8; root.detachesHiddenViews = true
        pin(root, to: view, inset: 12)
        for child in [heading, source, search, scroll, status, read, actions] { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        popover.contentViewController = self; popover.behavior = .transient; popover.delegate = self
        popover.animates = false
        popover.contentSize = NSSize(width: 660, height: 390)
        NotificationCenter.default.addObserver(self, selector: #selector(historyChanged), name: CommandHistoryStore.changed, object: history)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationActivated), name: NSApplication.didBecomeActiveNotification, object: NSApp)
    }
    required init?(coder: NSCoder) { fatalError("Use init(owner:history:)") }
    isolated deinit { token?.cancel(); task?.cancel(); NotificationCenter.default.removeObserver(self) }
    func show(_ mode: Mode, anchor: NSView) {
        close()
        if !NSApp.isActive, NSApp.activationPolicy() != .prohibited {
            pendingMode = mode; pendingAnchor = anchor
            anchor.window?.makeKeyAndOrderFront(nil); NSApp.activate()
            return
        }
        present(mode, anchor: anchor)
    }
    @objc private func applicationActivated() {
        // Activation completes asynchronously. Wait for the key-window transition before showing a transient popover.
        DispatchQueue.main.async { [weak self] in
            guard let self, let mode = self.pendingMode, let anchor = self.pendingAnchor, NSApp.isActive else { return }
            self.pendingMode = nil; self.pendingAnchor = nil
            self.present(mode, anchor: anchor)
        }
    }
    private func present(_ mode: Mode, anchor: NSView) {
        guard let owner, let plan = owner.currentPlan() else { return }
        guard owner.composer.string.utf8.count <= 65536 else {
            owner.reportMessage(toolText("草稿过长", "Draft too long"), toolText("历史与补全支持 64 KiB 以内的命令草稿。", "History and completion support command drafts up to 64 KiB.")); return
        }
        self.mode = mode; self.plan = plan; draft = owner.composer.string; selection = owner.composer.selectedRange()
        heading.stringValue = mode == .history ? toolText("命令历史 · 仅本次运行", "Command history · this run only") : toolText("命令与路径补全 · 仅填入草稿", "Command & path completion · draft only")
        pathContext = ShellPathCompletionContext.parse(draft, selection: selection)
        source.isHidden = mode == .history
        source.selectedSegment = mode == .completion && pathContext?.token.contains("/") == true ? 1 : 0
        search.stringValue = mode == .history ? "" : source.selectedSegment == 1 ? pathContext?.token ?? "" : draft.trimmingCharacters(in: .whitespacesAndNewlines)
        saveButton?.isHidden = mode != .history; removeButton?.isHidden = mode != .history; clearButton?.isHidden = mode != .history
        updateSearchPlaceholder()
        anchor.window?.makeKeyAndOrderFront(nil)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        view.window?.makeKeyAndOrderFront(nil)
        view.window?.makeFirstResponder(search)
        reload()
    }
    func close() { pendingMode = nil; pendingAnchor = nil; cancelQuery(); popover.close(); choices = []; table.reloadData() }
    func dispose() { close(); popover.contentViewController = nil; popover.delegate = nil; NotificationCenter.default.removeObserver(self) }
    func popoverDidClose(_ notification: Notification) { if !isShown { cancelQuery() } }
    private func cancelQuery() { epoch = UUID(); token?.cancel(); token = nil; task?.cancel(); task = nil }
    @objc private func historyChanged() { if isShown, mode == .history || source.selectedSegment == 0 { reload() } }
    @objc private func sourceChanged() {
        search.stringValue = source.selectedSegment == 1 ? pathContext?.token ?? "" : draft.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSearchPlaceholder()
        reload()
    }
    private func updateSearchPlaceholder() {
        search.placeholderString = source.selectedSegment == 1 ? toolText("路径前缀（相对于文件面板目录）", "Path prefix (relative to the file panel)") : toolText("搜索命令、名称或主机", "Search commands, names or hosts")
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.moveUp(_:)) {
            guard !choices.isEmpty else { return true }
            let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = max(0, min(choices.count - 1, table.selectedRow + delta))
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); table.scrollRowToVisible(row); return true
        }
        if selector == #selector(NSResponder.insertNewline(_:)) { insertSelection(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { close(); owner?.workspace?.focusComposer(); return true }
        return false
    }
    private var selected: Choice? { choices.indices.contains(table.selectedRow) ? choices[table.selectedRow] : nil }
    private var contextIsCurrent: Bool {
        guard let owner, let plan, let current = owner.currentPlan() else { return false }
        return plan.hasSameTargets(as: current) && owner.composer.string == draft && owner.composer.selectedRange() == selection
    }
    private func reload() {
        cancelQuery()
        guard let owner else { return }
        readButton?.isHidden = true; pendingPathSession = nil
        choices = []
        if mode == .completion && source.selectedSegment == 1 { reloadPaths(); return }
        let query = search.stringValue, preferred = owner.workspace?.selected?.endpointLabel
        choices = history.value.matching(query, preferredTarget: preferred).prefix(100).map { .history($0) }
        if mode == .completion {
            let commands = (owner.workspace?.store.value.commands ?? []).filter {
                query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.group.localizedCaseInsensitiveContains(query) || $0.text.localizedCaseInsensitiveContains(query)
            }
            choices += commands.prefix(max(0, 100 - choices.count)).map { .command($0) }
        }
        status.stringValue = choices.isEmpty ? toolText("暂无匹配。历史只记录本次运行中手动撰写并完整入队的命令。", "No matches. History contains manually composed commands queued during this run.")
            : toolText("仅填入草稿，不执行。快捷命令和参数草稿不重复记入历史；空格开头或勾选“不记录”的输入不记入。", "Inserts without execution. Quick-command drafts, leading-space input and No history input are not recorded.")
        reloadTable()
    }
    private func reloadTable() {
        table.reloadData()
        if !choices.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
        saveButton?.isEnabled = mode == .history && selected != nil
        removeButton?.isEnabled = mode == .history && selected != nil
        clearButton?.isEnabled = !history.value.entries.isEmpty
        insertButton?.isEnabled = selected != nil
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        insertButton?.isEnabled = selected != nil
        saveButton?.isEnabled = mode == .history && selected != nil
        removeButton?.isEnabled = mode == .history && selected != nil
    }
    private func reloadPaths() {
        guard let owner, contextIsCurrent, let plan, plan.recipients.count == 1,
              let recipient = plan.recipients.first,
              let session = owner.workspaceProvider().flatMap(\.sessions).first(where: { $0.id == recipient.sessionID }) ?? owner.workspace?.session(recipient.sessionID),
              session.inputGeneration == recipient.generation, let endpoint = session.sftpEndpoint,
              pathContext != nil else {
            status.stringValue = toolText("远端路径补全需要单一已连接的 SSH 目标；请把光标移到路径末尾。", "Remote paths need one connected SSH target and the caret at the end of the path.")
            reloadTable(); return
        }
        let identity = session.id.uuidString + session.inputGeneration.uuidString
        let base = SFTPBrowserCoordinator.shared.verifiedDirectory(for: session)
        if base == nil && !confirmedTargets.contains(identity) {
            guard approvePathTarget?(session) == true else {
                pendingPathSession = session; readButton?.isHidden = false
                status.stringValue = session.monitoringEndpointLabel + "\n" + toolText("请确认 SSH 入口。将从主目录读取路径，不跟随终端内嵌套 SSH。", "Confirm the SSH entry host. Reads paths from home, without following nested SSH.")
                reloadTable(); return
            }
            confirmedTargets.insert(identity)
        }
        do {
            let (directory, prefix) = try ShellPathCompletionContext.directoryAndPrefix(search.stringValue, base: base ?? ".")
            let cancellation = SFTPCancellation(), ticket = UUID(); token = cancellation; epoch = ticket
            status.stringValue = session.monitoringEndpointLabel + " · " + toolText("读取目录…", "Reading directory…"); reloadTable()
            task = Task { [weak self, weak session] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, !cancellation.isCancelled else { return }
                let result = await Task.detached(priority: .userInitiated) { () -> Result<SFTPDirectoryListing, Error> in
                    Result { let client = try SFTPClient(endpoint: endpoint, cancellation: cancellation); defer { client.close() }; return try client.listDirectory(directory) }
                }.value
                guard let self, self.epoch == ticket, !cancellation.isCancelled, self.contextIsCurrent,
                      session?.inputGeneration == recipient.generation, session?.canOpenSFTP == true else { return }
                self.task = nil; self.token = nil
                switch result {
                case .success(let listing):
                    self.choices = listing.entries.filter { $0.name != "." && $0.name != ".." && $0.name.hasPrefix(prefix) }
                        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.prefix(200).compactMap {
                            guard let replacement = ShellPathCompletionContext.replacement(directory: listing.path, entry: $0) else { return nil }
                            return .path($0.name + ($0.attributes.kind == .directory ? "/" : ""), replacement)
                        }
                    self.status.stringValue = (session?.monitoringEndpointLabel ?? "") + " · " + listing.path.display + "\n" + toolText("只插入路径，不执行；不可安全插入的名称请在文件面板操作。", "Inserts paths without executing. Use the file panel for names that cannot be safely inserted.")
                case .failure(let error): self.status.stringValue = error.localizedDescription
                }
                self.reloadTable()
            }
        } catch { status.stringValue = error.localizedDescription; reloadTable() }
    }
    @objc func insertSelection() {
        guard isShown, let owner, let selected, let plan, contextIsCurrent else { close(); return }
        close()
        switch selected {
        case .history(let entry): owner.loadHistoryEntry(entry, expected: plan)
        case .command(let command): owner.loadSuggestedCommand(command, expected: plan)
        case .path(_, let replacement):
            guard let pathContext else { return }
            let value = (draft as NSString).replacingCharacters(in: pathContext.range, with: replacement)
            owner.loadPathCompletion(value, expected: plan)
        }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { choices.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard choices.indices.contains(row) else { return nil }
        let choice = choices[row], title = NSTextField(labelWithString: choice.title)
        title.font = .monospacedSystemFont(ofSize: 12, weight: .regular); title.lineBreakMode = .byTruncatingMiddle
        let detail: String
        switch choice {
        case .history(let entry): detail = entry.targets.joined(separator: ", ") + " · " + DateFormatter.localizedString(from: entry.date, dateStyle: .none, timeStyle: .medium)
        case .command(let command): detail = command.group + " · " + toolText("快捷命令", "Quick command")
        case .path: detail = toolText("远端路径", "Remote path")
        }
        let subtitle = NSTextField(labelWithString: detail); subtitle.font = .systemFont(ofSize: 10); subtitle.textColor = .secondaryLabelColor; subtitle.lineBreakMode = .byTruncatingMiddle
        let stack = NSStackView(views: [title, subtitle]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 2
        title.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true; subtitle.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }
}
