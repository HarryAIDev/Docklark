import AppKit
import SessionCore

@MainActor
final class AIHistoryBrowserView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let search = NSSearchField()
    let scope = NSPopUpButton()
    let table = AIHistoryTable()
    var onClose: (() -> Void)?
    var onOpen: ((AIHistorySummary) -> Void)?
    var onRename: ((UUID, String) async throws -> Void)?
    var onDelete: ((UUID) async throws -> Void)?
    var loader: ((Int) async throws -> AIHistoryStore.BrowsePage)?
    private let root = NSStackView(), note = NSTextField(wrappingLabelWithString: "")
    private let empty = NSTextField(wrappingLabelWithString: "")
    private lazy var more = ActionButton("加载较早对话") { [weak self] in self?.load(reset: false) }
    private lazy var back = ActionButton("返回历史列表") { [weak self] in self?.showList() }
    private var listViews: [NSView] = []
    private var preview: AIHistoryReadOnlyPreview?
    private var entries: [AIHistorySummary] = []
    private(set) var visibleEntries: [AIHistorySummary] = []
    private var endpoint: String?, profileID: UUID?, currentID: UUID?
    private var nextOffset = 0, failures = 0
    private var hasMore = false, loading = false
    private var task: Task<Void, Never>?, ticket = UUID()
    init() {
        super.init(frame: .zero); identifier = .init("Docklark.AI.History.Browser")
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 9; root.detachesHiddenViews = true; root.distribution = .fill
        let title = NSTextField(labelWithString: "对话历史"); title.font = .systemFont(ofSize: 14, weight: .semibold)
        let reload = ActionButton("刷新") { [weak self] in self?.reload() }; reload.controlSize = .small
        reload.identifier = .init("Docklark.AI.History.Refresh")
        let close = ActionButton("关闭历史") { [weak self] in self?.onClose?() }
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil); close.imagePosition = .imageOnly; close.isBordered = false
        close.identifier = .init("Docklark.AI.History.Close"); close.setAccessibilityLabel("返回当前对话")
        append(NSStackView(views: [title, NSView(), reload, close]))
        search.placeholderString = "搜索标题和近期内容…"; search.delegate = self
        search.target = self; search.action = #selector(filterChanged)
        search.identifier = .init("Docklark.AI.History.Search"); search.setAccessibilityLabel("搜索历史对话")
        search.sendsSearchStringImmediately = true; search.sendsWholeSearchString = false
        search.maximumRecents = 0; search.recentsAutosaveName = nil
        scope.addItems(withTitles: ["全部对话", "当前连接"]); scope.controlSize = .small
        scope.identifier = .init("Docklark.AI.History.Scope"); scope.target = self; scope.action = #selector(filterChanged)
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let filters = NSStackView(views: [search, scope]); filters.spacing = 6; append(filters)
        note.font = .systemFont(ofSize: 10); note.textColor = .secondaryLabelColor; append(note)
        table.dataSource = self; table.delegate = self; table.rowHeight = 72; table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle; table.style = .plain
        table.backgroundColor = .controlBackgroundColor; table.gridStyleMask = []
        table.allowsMultipleSelection = false; table.target = self; table.action = #selector(openSelected)
        table.onReturn = { [weak self] in self?.openSelected() }; table.onEscape = { [weak self] in self?.onClose?() }
        table.identifier = .init("Docklark.AI.History.List"); table.setAccessibilityLabel("历史对话列表")
        let column = NSTableColumn(identifier: .init("conversation")); column.minWidth = 100; table.addTableColumn(column)
        let scroll = AIOverlayScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = table
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true; append(scroll)
        empty.font = .systemFont(ofSize: 12); empty.textColor = .secondaryLabelColor; empty.alignment = .center; append(empty)
        more.controlSize = .small; more.identifier = .init("Docklark.AI.History.More"); append(more)
        listViews = [filters, note, scroll, empty, more]
        back.controlSize = .small; back.identifier = .init("Docklark.AI.History.Back"); back.isHidden = true; append(back)
        pin(root, to: self, inset: 2)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func append(_ view: NSView) { root.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
    func updateConnection(endpoint: String?, profileID: UUID?, currentID: UUID?) {
        let changed = self.endpoint != endpoint || self.profileID != profileID || self.currentID != currentID
        self.endpoint = endpoint; self.profileID = profileID; self.currentID = currentID
        if changed { applyFilter() }
    }
    func reload() { showList(); load(reset: true) }
    func cancel() { ticket = UUID(); task?.cancel(); task = nil; loading = false }
    private func load(reset: Bool) {
        guard !loading || reset, let loader else { return }
        cancel(); let token = ticket; loading = true
        if reset { entries = []; nextOffset = 0; failures = 0; hasMore = false }
        updateStatus(); let offset = nextOffset
        task = Task { [weak self] in
            do {
                let page = try await loader(offset)
                guard let self, ticket == token, !Task.isCancelled else { return }
                let ids = Set(entries.map(\.id)); entries += page.entries.filter { !ids.contains($0.id) }
                entries.sort { $0.conversation.updatedAt > $1.conversation.updatedAt }
                nextOffset = page.nextOffset; hasMore = page.hasMore; failures += page.failed; loading = false; applyFilter()
            } catch {
                guard let self, ticket == token, !Task.isCancelled else { return }
                loading = false; updateStatus(); showError((error as? AIError)?.localizedDescription ?? AIError.storageUnavailable.localizedDescription)
                empty.stringValue = "暂时无法读取历史，请点击刷新重试。"; empty.isHidden = !visibleEntries.isEmpty
            }
        }
    }
    func showError(_ text: String) { note.stringValue = text }
    func controlTextDidChange(_ obj: Notification) { applyFilter() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) { openSelected(); return true }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            if !visibleEntries.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false); window?.makeFirstResponder(table) }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { onClose?(); return true }
        return false
    }
    @objc private func filterChanged() { applyFilter() }
    func applyFilter() {
        visibleEntries = entries.filter { (scope.indexOfSelectedItem == 0 || $0.belongs(to: endpoint, profileID: profileID)) && $0.matches(search.stringValue) }
        table.reloadData()
        if let i = visibleEntries.firstIndex(where: { $0.id == currentID }) { table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false) }
        else if !visibleEntries.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
        updateStatus()
    }
    private func updateStatus() {
        note.stringValue = loading ? "正在读取历史…" : "\(visibleEntries.count) 条 · 搜索已加载对话的标题和最近内容" + (failures > 0 ? " · \(failures) 条无法读取，原文件已保留" : "")
        empty.stringValue = entries.isEmpty && !loading ? "暂无历史对话" : "暂无匹配结果"; empty.isHidden = !visibleEntries.isEmpty || loading
        more.isHidden = !hasMore; more.isEnabled = !loading; table.isEnabled = !loading
    }
    func numberOfRows(in tableView: NSTableView) -> Int { visibleEntries.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visibleEntries.indices.contains(row) else { return nil }; let entry = visibleEntries[row]
        let title = NSTextField(labelWithString: entry.conversation.title); title.font = .systemFont(ofSize: 12, weight: .medium)
        title.lineBreakMode = .byTruncatingTail; title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.init(1), for: .horizontal)
        let formatter = RelativeDateTimeFormatter(); formatter.unitsStyle = .abbreviated
        let time = NSTextField(labelWithString: abs(entry.conversation.updatedAt.timeIntervalSinceNow) < 60 ? "刚刚" : formatter.localizedString(for: entry.conversation.updatedAt, relativeTo: Date()))
        time.font = .systemFont(ofSize: 10); time.textColor = .secondaryLabelColor
        let actions = ActionButton("更多操作") {}
        actions.handler = { [weak self, weak actions] in if let actions { self?.actions(for: entry, anchor: actions) } }
        actions.identifier = .init("Docklark.AI.History.Actions." + entry.id.uuidString)
        actions.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil); actions.imagePosition = .imageOnly; actions.isBordered = false
        actions.setAccessibilityLabel("对话操作：" + entry.conversation.title); actions.widthAnchor.constraint(equalToConstant: 24).isActive = true
        let heading = NSStackView(views: [title, time, actions]); heading.spacing = 5; heading.distribution = .fill
        let host = NSTextField(labelWithString: entry.conversation.endpoint + (entry.modelLabel.isEmpty ? "" : " · " + entry.modelLabel))
        host.font = .systemFont(ofSize: 10); host.textColor = .secondaryLabelColor; host.lineBreakMode = .byTruncatingMiddle
        let snippet = NSTextField(labelWithString: entry.preview); snippet.font = .systemFont(ofSize: 11); snippet.textColor = .secondaryLabelColor; snippet.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [heading, host, snippet]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 3
        for child in stack.arrangedSubviews { child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        let cell = NSView(); pin(stack, to: cell, inset: 7); cell.toolTip = entry.conversation.title + "\n" + entry.conversation.endpoint + "\n" + entry.conversation.updatedAt.formatted()
        let separator = NSBox(); separator.boxType = .separator; separator.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(separator)
        NSLayoutConstraint.activate([separator.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 7), separator.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -7), separator.bottomAnchor.constraint(equalTo: cell.bottomAnchor), separator.heightAnchor.constraint(equalToConstant: 1)])
        return cell
    }
    @objc func openSelected() { guard visibleEntries.indices.contains(table.selectedRow), !loading else { return }; onOpen?(visibleEntries[table.selectedRow]) }
    private func actions(for entry: AIHistorySummary, anchor: NSView) {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("重命名…") { [weak self] in self?.rename(entry) })
        menu.addItem(ActionMenuItem("删除对话…") { [weak self] in self?.delete(entry) })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY), in: anchor)
    }
    private func rename(_ entry: AIHistorySummary) {
        guard let window, let onRename else { return }
        let field = NSTextField(string: entry.conversation.title); field.frame.size = NSSize(width: 340, height: 26)
        field.identifier = .init("Docklark.AI.History.Rename")
        let alert = NSAlert(); alert.messageText = "重命名对话"; alert.accessoryView = field; alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertFirstButtonReturn, !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            Task { @MainActor [weak self] in
                do { try await onRename(entry.id, field.stringValue); self?.reload() }
                catch { self?.note.stringValue = error.localizedDescription }
            }
        }
    }
    private func delete(_ entry: AIHistorySummary) {
        guard let window, let onDelete else { return }
        let alert = NSAlert(); alert.messageText = "删除本机对话？"; alert.informativeText = entry.conversation.title + "\n" + entry.conversation.endpoint
        alert.addButton(withTitle: "删除"); alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertFirstButtonReturn else { return }
            Task { @MainActor [weak self] in
                do { try await onDelete(entry.id); self?.reload() }
                catch { self?.note.stringValue = error.localizedDescription }
            }
        }
    }
    func showPreview(_ conversation: AIConversation) {
        if let preview { root.removeArrangedSubview(preview); preview.removeFromSuperview() }; listViews.forEach { $0.isHidden = true }; back.isHidden = false
        let next = AIHistoryReadOnlyPreview(conversation); preview = next; append(next)
    }
    private func showList() {
        if let preview { root.removeArrangedSubview(preview); preview.removeFromSuperview() }; preview = nil
        listViews.forEach { $0.isHidden = false }; back.isHidden = true; applyFilter()
    }
    override func cancelOperation(_ sender: Any?) { onClose?() }
}

@MainActor
final class AIHistoryTable: NSTableView {
    var onReturn: (() -> Void)?, onEscape: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn?() }
        else if event.keyCode == 53 { onEscape?() }
        else { super.keyDown(with: event) }
    }
}

@MainActor
private final class AIHistoryReadOnlyPreview: NSView {
    private let conversation: AIConversation
    private let root = NSStackView(), document = ToolDocumentStack(), scroll = AIOverlayScrollView()
    private var limit = 40
    init(_ conversation: AIConversation) {
        self.conversation = conversation; super.init(frame: .zero)
        let label = NSTextField(wrappingLabelWithString: AIContextPolicy.redact(conversation.title) + "\n原连接：" + conversation.endpoint + "\n仅查看历史；继续对话请先切换到原连接。")
        label.font = .systemFont(ofSize: 11); label.textColor = .secondaryLabelColor
        label.identifier = .init("Docklark.AI.History.ReadOnly")
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 9; root.addArrangedSubview(label); root.addArrangedSubview(scroll)
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        document.orientation = .vertical; document.alignment = .leading; document.spacing = 12; scroll.documentView = document; scroll.hasVerticalScroller = true
        document.translatesAutoresizingMaskIntoConstraints = false; document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        pin(root, to: self); render()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func render() {
        document.arrangedSubviews.forEach { document.removeArrangedSubview($0); $0.removeFromSuperview() }
        if conversation.messages.count > limit {
            let earlier = ActionButton("显示较早消息") { [weak self] in guard let self else { return }; limit += 40; render() }
            earlier.controlSize = .small; document.addArrangedSubview(earlier)
        }
        for message in conversation.messages.suffix(limit) {
            let row = AIMessageRow(message: message, stage: { _, _ in }, save: { _ in }, execute: { _, _ in })
            disableExecution(row); document.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: document.widthAnchor).isActive = true
        }
    }
    private func disableExecution(_ view: NSView) {
        if let button = view as? NSButton,
           ["Docklark.AI.StageCommand", "Docklark.AI.ExecuteCommand"].contains(button.identifier?.rawValue ?? "") || button.title == "存为快捷命令" { button.isEnabled = false }
        view.subviews.forEach(disableExecution)
    }
}
