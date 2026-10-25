import AppKit
import SessionCore

@MainActor
final class WorkspaceConnectionSidebar: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private weak var workspace: SessionWindowController?
    private let search = NSSearchField(), folders = NSPopUpButton(), table = NSTableView()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private var rows: [(name: String, detail: String, action: () -> Void)] = []
    init(workspace: SessionWindowController) {
        self.workspace = workspace; super.init(nibName: nil, bundle: nil)
        view = NSView(); search.placeholderString = toolText("搜索连接和会话", "Search connections & sessions"); search.delegate = self
        folders.target = self; folders.action = #selector(reload); folders.setAccessibilityLabel(toolText("连接目录", "Connection folder"))
        let column = NSTableColumn(identifier: .init("name")); column.title = toolText("连接与会话", "Connections & sessions"); table.addTableColumn(column)
        table.headerView = nil; table.style = .sourceList; table.rowHeight = 48; table.delegate = self; table.dataSource = self
        table.target = self; table.doubleAction = #selector(openSelected)
        table.setAccessibilityLabel(toolText("连接与已打开会话", "Connections and open sessions"))
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor; detail.maximumNumberOfLines = 3
        let open = ActionButton(toolText("打开", "Open")) { [weak self] in self?.openSelected() }
        let manage = ActionButton(toolText("管理…", "Manage…")) { [weak workspace] in workspace?.onManageConnections?() }
        let buttons = NSStackView(views: [open, manage]); buttons.spacing = 8
        let root = NSStackView(views: [search, folders, scroll, detail, buttons]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        pin(root, to: view, inset: 10); for child in [search, folders, scroll, detail, buttons] { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: CatalogStore.changed, object: workspace.store)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: SSHSession.lifecycleChanged, object: nil)
        reload()
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }
    func controlTextDidChange(_ obj: Notification) { reload() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.moveUp(_:)) {
            guard !rows.isEmpty else { return true }
            let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let index = min(rows.count - 1, max(0, table.selectedRow + delta))
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false); table.scrollRowToVisible(index); return true
        }
        return false
    }
    @objc func reload() {
        guard let workspace else { return }
        let old = folders.selectedItem?.representedObject as? String
        folders.removeAllItems(); folders.addItem(withTitle: toolText("所有连接", "All connections"))
        folders.addItem(withTitle: toolText("收藏", "Favorites")); folders.lastItem?.representedObject = "#favorites"
        for path in workspace.store.value.allConnectionFolders { folders.addItem(withTitle: ConnectionFolder.displayPath(path)); folders.lastItem?.representedObject = path }
        if let item = folders.itemArray.first(where: { $0.representedObject as? String == old }) { folders.select(item) }
        let query = search.stringValue, folder = folders.selectedItem?.representedObject as? String
        rows = []
        for window in SessionMoveCoordinator.shared.registeredWorkspaces where window.store === workspace.store {
            for session in window.sessions where query.isEmpty || (session.displayName + session.endpointLabel).localizedCaseInsensitiveContains(query) {
                rows.append((session.state.indicator + " " + session.displayName,
                    toolText("已打开 · ", "Open · ") + session.endpointLabel, { [weak window, weak session] in
                        guard let window, let session else { return }; window.select(session.id); window.window?.makeKeyAndOrderFront(nil)
                    }))
            }
        }
        for profile in workspace.store.value.connections where profile.matches(query) && (folder == nil || folder == "#favorites" && profile.favorite || profile.group == folder || profile.group.hasPrefix((folder ?? "") + "/")) {
            rows.append((profile.name, "\(profile.username)@\(profile.host):\(profile.port)", { [weak workspace] in workspace?.connectionActions.connect([profile.id]) }))
        }
        table.reloadData(); detail.stringValue = toolText("双击打开；已打开项定位到原会话。", "Double-click to open; open sessions are revealed in place.")
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let value = rows[row], text = NSTextField(wrappingLabelWithString: value.name + "\n" + value.detail)
        text.font = .systemFont(ofSize: 12); text.maximumNumberOfLines = 2; text.toolTip = value.name + "\n" + value.detail; return text
    }
    func tableViewSelectionDidChange(_ notification: Notification) { if rows.indices.contains(table.selectedRow) { detail.stringValue = rows[table.selectedRow].detail } }
    @objc private func openSelected() { guard rows.indices.contains(table.selectedRow) else { return }; rows[table.selectedRow].action() }
}

@MainActor
final class WorkspaceQuickSwitcher: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private weak var workspace: SessionWindowController?
    private let search = NSSearchField(), table = NSTableView()
    private var rows: [(String, String, () -> Void)] = []
    init(workspace: SessionWindowController) {
        self.workspace = workspace
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 740, height: 520), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: panel); panel.title = toolText("快速切换", "Quick switcher"); panel.isReleasedWhenClosed = false; panel.minSize = NSSize(width: 560, height: 360)
        search.placeholderString = toolText("搜索连接、会话、命令、工作区或功能", "Search connections, sessions, commands, workspaces or actions")
        // Filtering must never dispatch a connection, command or application action.
        // NSSearchField otherwise invokes its action automatically after a typing delay.
        search.sendsWholeSearchString = true; search.sendsSearchStringImmediately = false
        search.delegate = self; search.target = nil; search.action = nil
        search.identifier = .init("Docklark.QuickSwitcher.Search")
        let column = NSTableColumn(identifier: .init("entry")); table.addTableColumn(column); table.headerView = nil
        table.rowHeight = 44; table.style = .inset; table.delegate = self; table.dataSource = self; table.target = self; table.doubleAction = #selector(openSelected)
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        let root = NSStackView(views: [search, scroll]); root.orientation = .vertical; root.spacing = 12; root.alignment = .leading
        pin(root, to: panel.contentView!, inset: 16)
        for child in [search, scroll] { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        panel.initialFirstResponder = search; reload()
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }
    func present() { window?.center(); showWindow(nil); window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(search) }
    func controlTextDidChange(_ obj: Notification) { reload() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { window?.orderOut(nil); workspace?.window?.makeKeyAndOrderFront(nil); return true }
        if selector == #selector(NSResponder.insertNewline(_:)) { openSelected(); return true }
        if selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.moveUp(_:)) {
            guard !rows.isEmpty else { return true }
            let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let index = min(rows.count - 1, max(0, table.selectedRow + delta))
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false); table.scrollRowToVisible(index); return true
        }
        return false
    }
    private func reload() {
        guard let workspace else { return }; rows = []
        for window in SessionMoveCoordinator.shared.registeredWorkspaces where window.store === workspace.store {
            for session in window.sessions {
                rows.append((session.displayName, toolText("会话 · ", "Session · ") + session.endpointLabel, { [weak window, weak session] in guard let window, let session else { return }; window.select(session.id); window.window?.makeKeyAndOrderFront(nil) }))
            }
        }
        for profile in workspace.store.value.connections { rows.append((profile.name, toolText("连接 · ", "Connection · ") + "\(profile.username)@\(profile.host):\(profile.port) · \(profile.group)", { [weak workspace] in workspace?.connectionActions.connect([profile.id]) })) }
        for command in workspace.store.value.commands {
            let targetID = workspace.selected?.id, generation = workspace.selected?.inputGeneration
            rows.append((command.name, toolText("命令 · ", "Command · ") + CommandGroup.displayName(command.group) + " · " + (command.secretReference != nil ? "••••••" : command.detail ?? "") + " · " + (workspace.selected?.displayName ?? toolText("暂无目标", "No target")), { [weak workspace] in
                guard let workspace, workspace.selected?.id == targetID, workspace.selected?.inputGeneration == generation else { return }
                workspace.commandController.useCommand(command, scope: .activeSession)
            }))
        }
        for snapshot in WorkspaceSnapshotStore.forCatalog(workspace.store).contents.saved { rows.append((snapshot.name, toolText("工作区", "Workspace"), { [weak workspace] in workspace?.restoreNamedWorkspace?(snapshot) })) }
        if let menus = workspace.commandMenus {
            for command in WorkspaceMenuCommand.allCases where command != .quickSwitch {
                rows.append((command.title, toolText("功能", "Action"), { [weak workspace, weak menus] in
                    guard let workspace, let menus else { return }
                    let scope = WorkspaceMenuScope(system: false, owner: workspace), item = menus.toolbarItem(command, scope: WorkspaceMenuScope(system: false, owner: workspace))
                    if menus.toolbarEnabled(item, scope: scope) { menus.performToolbar(item, scope: scope) }
                }))
            }
        }
        let query = search.stringValue
        rows = Array(rows.filter { query.isEmpty || ($0.0 + $0.1).localizedCaseInsensitiveContains(query) }.prefix(200))
        table.reloadData(); if !rows.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { NSTextField(wrappingLabelWithString: rows[row].0 + "\n" + rows[row].1) }
    @objc private func openSelected() {
        guard let workspace, rows.indices.contains(table.selectedRow) else { return }
        let action = rows[table.selectedRow].2; window?.orderOut(nil); workspace.window?.makeKeyAndOrderFront(nil); action()
    }
}

extension SessionWindowController {
    func saveNamedWorkspace() {
        let form = WorkbenchForm(title: toolText("保存工作区", "Save workspace"), size: NSSize(width: 620, height: 380)), name = NSTextField()
        form.addRow(toolText("名称", "Name"), name)
        form.body.addArrangedSubview(NSTextField(wrappingLabelWithString: toolText("保存本应用所有窗口的布局和连接引用。恢复时手动连接，不保存草稿和终端输出。", "Save all workspace windows and connection references. Restoring requires manual connections; drafts and terminal output are excluded.")))
        form.validate = { guard !name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ConfigurationError("请输入名称 / Enter a name") } }
        guard form.run() else { return }
        let snapshots = WorkspaceSnapshotStore.forCatalog(store)
        let value = WorkspaceSnapshot(name: name.stringValue, windows: SessionMoveCoordinator.shared.registeredWorkspaces.filter { $0.store === store }.map { $0.snapshot() })
        if !snapshots.save(value, named: true) { message(toolText("工作区未保存", "Workspace was not saved"), snapshots.error ?? "") }
    }
    func makeWorkspacesMenu() -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        menu.addItem(ActionMenuItem(toolText("保存当前工作区…", "Save current workspace…")) { [weak self] in self?.saveNamedWorkspace() })
        let store = WorkspaceSnapshotStore.forCatalog(store)
        if let last = store.contents.last { menu.addItem(ActionMenuItem(toolText("恢复上次布局", "Restore last layout")) { [weak self] in self?.restoreNamedWorkspace?(last) }) }
        menu.addItem(.separator())
        for snapshot in store.contents.saved { menu.addItem(ActionMenuItem(snapshot.name) { [weak self] in self?.restoreNamedWorkspace?(snapshot) }) }
        return menu
    }
}
