import AppKit
import SessionCore

@MainActor
private final class CommandTargetTable: NSTableView {
    var toggleRow: ((Int) -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { toggleRow?(selectedRow); return }
        super.keyDown(with: event)
    }
}

@MainActor
final class CommandTargetPickerController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    enum Row {
        case folder(String, [UUID], UInt32?)
        case session(CommandTargetEntry)
        case heading(String)
    }
    private weak var commandOwner: WorkspaceCommandController?
    let search = NSSearchField()
    private let table = CommandTargetTable()
    let status = NSTextField(labelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let clear = ActionButton(toolText("清空选择", "Clear selection")) {}
    private let edit = ActionButton(toolText("修改目标…", "Edit targets…")) {}
    private(set) var rows: [Row] = []
    private(set) var selecting = false
    init(commandOwner: WorkspaceCommandController) {
        self.commandOwner = commandOwner
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.minSize = NSSize(width: 560, height: 320)
        super.init(window: panel)
        panel.title = toolText("命令发送目标", "Command recipients")
        search.placeholderString = toolText("搜索名称、地址、目录或窗口", "Search name, address, folder or window")
        search.delegate = self; search.identifier = .init("Docklark.CommandTargets.Search")
        search.sendsSearchStringImmediately = false; search.target = nil; search.action = nil
        search.setAccessibilityLabel(panel.title)
        let column = NSTableColumn(identifier: .init("target")); table.addTableColumn(column)
        table.headerView = nil; table.rowHeight = 56; table.style = .inset
        table.delegate = self; table.dataSource = self; table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel(toolText("发送目标与状态", "Recipients and readiness"))
        table.toggleRow = { [weak self] index in self?.toggle(row: index) }
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        clear.handler = { [weak self] in self?.commandOwner?.setSelectedSessions([]) }
        edit.handler = { [weak self] in
            guard let self, let owner = self.commandOwner else { return }
            let ids = Set(owner.targetPresentation?.entries.map(\.id) ?? [])
            selecting = true; owner.selectCommandTargets(ids); reload()
        }
        let done = ActionButton(toolText("完成", "Done")) { [weak self] in self?.close() }
        let buttons = NSStackView(views: [status, clear, edit, done]); buttons.spacing = 10
        status.font = .systemFont(ofSize: 11); status.lineBreakMode = .byTruncatingTail
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for button in [clear, edit, done] { button.setContentCompressionResistancePriority(.required, for: .horizontal) }
        hint.font = .systemFont(ofSize: 11); hint.textColor = .secondaryLabelColor
        let root = NSStackView(views: [search, scroll, hint, buttons]); root.orientation = .vertical; root.spacing = 10; root.alignment = .leading
        pin(root, to: panel.contentView!, inset: 14)
        for child in [search, scroll, hint, buttons] { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        panel.initialFirstResponder = search
    }
    required init?(coder: NSCoder) { fatalError("Use init(commandOwner:)") }
    func present(selecting: Bool) {
        self.selecting = selecting; reload()
        if window?.isVisible != true { window?.center() }
        showWindow(nil); window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(search)
    }
    func reload() {
        guard let commandOwner else { return }
        if selecting, commandOwner.scope != .selectedSessions || commandOwner.hasTemporaryScope { selecting = false }
        let previousKey = rows.indices.contains(table.selectedRow) ? key(for: rows[table.selectedRow]) : nil
        let selected = commandOwner.commandTargetSelection
        let entries = (selecting ? commandOwner.availableCommandTargets() : commandOwner.targetPresentation?.entries ?? []).filter { $0.matches(search.stringValue) }
        rows = []
        let remote = entries.filter(\.isOrdinarySSH)
        let folders = Set(remote.compactMap(\.folder).flatMap(ConnectionFolder.ancestors))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for folder in folders {
            let children = remote.filter { $0.folder.map { ConnectionFolder.contains($0, in: folder) } == true }
            rows.append(.folder(folder, children.map(\.id), children.first(where: { $0.folder == folder })?.folderColor ?? commandOwner.workspace?.store.value.connectionFolderColor(for: folder)))
            rows += remote.filter { $0.folder == folder }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(Row.session)
        }
        let others = entries.filter { !$0.isOrdinarySSH }
        if !others.isEmpty {
            rows.append(.heading(toolText("其他会话（逐项选择）", "Other sessions (select individually)")))
            rows += others.map(Row.session)
        }
        table.reloadData()
        if let previousKey, let index = rows.firstIndex(where: { key(for: $0) == previousKey }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        clear.isHidden = !selecting; edit.isHidden = selecting
        hint.stringValue = selecting
            ? toolText("目录全选仅包含当前搜索中列出的 SSH 会话；新开的会话不会自动加入。空格切换勾选，Esc 关闭。", "Folder selection includes only SSH sessions listed in the current search. Newly opened sessions do not join. Space toggles; Esc closes.")
            : toolText("当前发送计划的完整名单；使用“修改目标…”切换为指定会话。Esc 关闭。", "All recipients of the current delivery plan. Use Edit targets to select individual sessions. Esc closes.")
        let count = selecting ? selected.count : commandOwner.targetPresentation?.entries.count ?? 0
        let blocked = commandOwner.targetPresentation?.blockedCount ?? 0
        status.stringValue = toolText("已选 \(count) 个 · \(blocked) 个不可发送", "\(count) selected · \(blocked) unavailable")
        status.textColor = blocked > 0 ? .systemOrange : .secondaryLabelColor
    }
    private func key(for row: Row) -> String {
        switch row {
        case .folder(let path, _, _): "folder:" + path
        case .session(let entry): "session:" + entry.id.uuidString
        case .heading(let title): "heading:" + title
        }
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { close(); return true }
        if selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.moveUp(_:)) {
            guard !rows.isEmpty else { return true }
            let index = max(0, min(rows.count - 1, table.selectedRow + (selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1)))
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false); table.scrollRowToVisible(index)
            window?.makeFirstResponder(table); return true
        }
        return false
    }
    override func cancelOperation(_ sender: Any?) { close() }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .session = rows[row] { return 56 }; return 30
    }
    func toggle(row: Int) {
        guard rows.indices.contains(row) else { return }
        toggle(item: rows[row])
    }
    private func toggle(item: Row) {
        guard selecting, let commandOwner, commandOwner.scope == .selectedSessions, !commandOwner.hasTemporaryScope else { return }
        var selection = commandOwner.commandTargetSelection
        let available = commandOwner.availableCommandTargets().filter { !$0.isMissing }
        switch item {
        case .folder(_, let ids, _):
            let ids = Set(ids).intersection(available.filter(\.isOrdinarySSH).map(\.id))
            if ids.isSubset(of: selection) { selection.subtract(ids) } else { selection.formUnion(ids) }
        case .session(let entry):
            if selection.contains(entry.id) { selection.remove(entry.id) }
            else if available.contains(where: { $0.id == entry.id }) { selection.insert(entry.id) }
        case .heading: return
        }
        commandOwner.setSelectedSessions(selection)
        reload()
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let selected = commandOwner?.commandTargetSelection ?? []
        let item = rows[row]
        let button = ActionButton("") { [weak self] in self?.toggle(item: item) }
        button.setButtonType(.switch); button.allowsMixedState = true; button.isEnabled = selecting
        button.font = .systemFont(ofSize: 12)
        button.cell?.lineBreakMode = .byTruncatingMiddle
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        switch item {
        case .folder(let path, let ids, let color):
            let ids = Set(ids)
            button.title = ConnectionFolder.displayPath(path) + " (\(ids.count))"
            button.state = ids.isSubset(of: selected) ? .on : (ids.isDisjoint(with: selected) ? .off : .mixed)
            button.setAccessibilityLabel(button.title + toolText(" · 勾选当前筛选结果及子目录", " · Select listed sessions and subfolders"))
            let dot = FolderColorStyle.label("", color: color)
            dot.widthAnchor.constraint(equalToConstant: 14).isActive = true
            let row = NSStackView(views: [dot, button]); row.spacing = 4; row.alignment = .centerY
            return row
        case .heading(let title):
            let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: 11, weight: .semibold); label.textColor = .secondaryLabelColor
            return label
        case .session(let entry):
            button.title = entry.name; button.state = selected.contains(entry.id) ? .on : .off
            button.isEnabled = selecting && (!entry.isMissing || selected.contains(entry.id))
            button.setAccessibilityLabel(entry.name + " · " + entry.detail)
            let detail = NSTextField(labelWithString: entry.detail)
            detail.font = .systemFont(ofSize: 10); detail.textColor = entry.canSend ? .secondaryLabelColor : .systemOrange
            detail.lineBreakMode = .byTruncatingMiddle
            let stack = NSStackView(views: [button, detail]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 2
            stack.toolTip = entry.name + "\n" + entry.detail
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            button.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return stack
        }
    }
}
