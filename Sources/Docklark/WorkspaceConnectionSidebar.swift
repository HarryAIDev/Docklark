import AppKit
import SessionCore

@MainActor
final class WorkspaceConnectionSidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    private weak var workspace: SessionWindowController?
    private let search = NSSearchField()
    private let favorites = NSButton()
    private let outline = ConnectionSidebarOutline()
    private let detailScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 224, height: 160))
    private let detailRows = NSStackView()
    private var fields: [NSTextField] = []
    private let placeholder = NSTextField(wrappingLabelWithString: toolText("请选择连接或会话", "Select a connection or session"))
    private var openButton: ActionButton!
    private var propertiesButton: ActionButton!
    private var roots: [ConnectionSidebarNode] = []
    private var nodes: [ConnectionSidebarItem.ID: ConnectionSidebarNode] = [:]
    private var snapshot: [ConnectionSidebarItem]?
    private var expanded: Set<ConnectionSidebarItem.ID> = [.openSessions, .allConnections]
    private var rebuilding = false
    private var filtering = false
    private var reloadPending = false
    private var displayedDetailID: ConnectionSidebarItem.ID?

    init(workspace: SessionWindowController) {
        self.workspace = workspace; super.init(nibName: nil, bundle: nil)
        search.placeholderString = toolText("搜索连接和会话", "Search connections & sessions")
        search.delegate = self; search.target = nil; search.action = nil
        search.sendsWholeSearchString = true; search.sendsSearchStringImmediately = false
        search.identifier = .init("Docklark.ConnectionSidebar.Search")
        favorites.setButtonType(.toggle); favorites.bezelStyle = .rounded
        favorites.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)
        favorites.alternateImage = NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)
        favorites.imagePosition = .imageOnly; favorites.title = ""
        favorites.toolTip = toolText("仅收藏（已保存连接）", "Favorites only (saved connections)")
        favorites.setAccessibilityLabel(favorites.toolTip); favorites.identifier = .init("Docklark.ConnectionSidebar.Favorites")
        favorites.target = self; favorites.action = #selector(reload)
        let column = NSTableColumn(identifier: .init("name")); outline.addTableColumn(column); outline.outlineTableColumn = column
        outline.headerView = nil; outline.style = .sourceList; outline.rowHeight = 22
        outline.intercellSpacing = NSSize(width: 0, height: 0); outline.indentationPerLevel = 12
        outline.delegate = self; outline.dataSource = self; outline.target = self; outline.doubleAction = #selector(openSelected)
        outline.openSelection = { [weak self] in self?.openSelected() }
        outline.contextMenu = { [weak self] row in self?.makeContextMenu(row: row) ?? NSMenu() }
        outline.identifier = .init("Docklark.ConnectionSidebar.Tree")
        outline.setAccessibilityLabel(toolText("连接与已打开会话", "Connections and open sessions"))
        let scroll = NSScrollView(); scroll.documentView = outline; scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        buildDetails()
        openButton = ActionButton(toolText("打开", "Open")) { [weak self] in self?.openSelected() }
        propertiesButton = ActionButton(toolText("属性…", "Properties…")) { [weak self] in self?.editSelected() }
        let manage = ActionButton(toolText("管理…", "Manage…")) { [weak workspace] in workspace?.onManageConnections?() }
        for (button, id) in [(openButton!, "Open"), (propertiesButton!, "Properties"), (manage, "Manage")] {
            button.identifier = .init("Docklark.ConnectionSidebar." + id)
            button.font = .systemFont(ofSize: 11); button.controlSize = .small
        }
        let buttons = NSStackView(views: [openButton, propertiesButton, manage]); buttons.spacing = 4
        buttons.distribution = .fillProportionally
        view = ConnectionSidebarSurface(search: search, favorites: favorites, tree: scroll, details: detailScroll, buttons: buttons)
        view.identifier = .init("Docklark.ConnectionSidebar")
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: CatalogStore.changed, object: workspace.store)
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleReload), name: SSHSession.lifecycleChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleReload), name: WorkspaceCommandController.recipientsChanged, object: nil)
        reload()
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }

    private func buildDetails() {
        detailScroll.hasVerticalScroller = true; detailScroll.autohidesScrollers = true
        detailScroll.borderType = .lineBorder; detailScroll.identifier = .init("Docklark.ConnectionSidebar.Details")
        let document = ToolDocumentView(); document.translatesAutoresizingMaskIntoConstraints = false
        detailScroll.documentView = document
        detailRows.orientation = .vertical; detailRows.alignment = .leading; detailRows.spacing = 0
        let labels = [toolText("名称", "Name"), toolText("主机", "Host"), toolText("用户名", "User"),
                      toolText("协议", "Protocol"), toolText("端口", "Port"), toolText("说明", "Notes")]
        let keys = ["Name", "Host", "User", "Protocol", "Port", "Notes"]
        for (index, title) in labels.enumerated() {
            let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: 11); label.textColor = .secondaryLabelColor
            label.widthAnchor.constraint(equalToConstant: 52).isActive = true
            let field = NSTextField(wrappingLabelWithString: "")
            field.font = .systemFont(ofSize: 11); field.isSelectable = true
            field.maximumNumberOfLines = index == 5 ? 0 : 1; field.lineBreakMode = index == 5 ? .byWordWrapping : .byTruncatingMiddle
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.identifier = .init("Docklark.ConnectionSidebar.Detail." + keys[index]); field.setAccessibilityLabel(title)
            let row = NSStackView(views: [label, field]); row.spacing = 6; row.alignment = .firstBaseline
            row.edgeInsets = NSEdgeInsets(top: 3, left: 5, bottom: 3, right: 5)
            detailRows.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: detailRows.widthAnchor).isActive = true
            if index < 5 { let line = NSBox(); line.boxType = .separator; detailRows.addArrangedSubview(line); line.widthAnchor.constraint(equalTo: detailRows.widthAnchor).isActive = true }
            fields.append(field)
        }
        pin(detailRows, to: document)
        document.widthAnchor.constraint(equalTo: detailScroll.contentView.widthAnchor).isActive = true
        placeholder.font = .systemFont(ofSize: 11); placeholder.textColor = .secondaryLabelColor
        placeholder.translatesAutoresizingMaskIntoConstraints = false; detailScroll.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: detailScroll.leadingAnchor, constant: 8),
            placeholder.trailingAnchor.constraint(equalTo: detailScroll.trailingAnchor, constant: -8),
            placeholder.topAnchor.constraint(equalTo: detailScroll.topAnchor, constant: 8)
        ])
    }

    func controlTextDidChange(_ obj: Notification) { reload() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === search, !textView.hasMarkedText() else { return false }
        if selector == #selector(NSResponder.insertNewline(_:)) { openSelected(); return true }
        if selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.moveUp(_:)) {
            guard outline.numberOfRows > 0 else { return true }
            let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = min(outline.numberOfRows - 1, max(0, outline.selectedRow + delta))
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); outline.scrollRowToVisible(row)
            return true
        }
        return false
    }
    @objc private func scheduleReload() {
        guard !reloadPending else { return }; reloadPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }; self.reloadPending = false; self.reload()
        }
    }
    @objc func reload() {
        guard let workspace else { return }
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFiltering = !query.isEmpty || favorites.state == .on
        let revealMovedSelection = !filtering && !isFiltering
        let next = ConnectionSidebarItem.roots(workspace: workspace, query: query, favorites: favorites.state == .on)
        guard snapshot != next || filtering != isFiltering else { return }
        let selectedID = selectedNode?.item.id
        if snapshot == nil {
            for path in workspace.store.value.allConnectionFolders where ConnectionFolder.parent(of: path) == nil { expanded.insert(.folder(path)) }
        }
        snapshot = next; filtering = isFiltering; rebuilding = true
        defer { rebuilding = false; updateDetails() }
        roots = next.map(ConnectionSidebarNode.init); nodes = [:]
        func index(_ node: ConnectionSidebarNode) { nodes[node.item.id] = node; node.children.forEach(index) }
        roots.forEach(index)
        outline.reloadData()
        func restore(_ node: ConnectionSidebarNode) {
            if node.item.id.isContainer && (filtering || expanded.contains(node.item.id)) { outline.expandItem(node) }
            node.children.forEach(restore)
        }
        roots.forEach(restore)
        // A saved connection may have moved to a collapsed folder while its editor was open.
        func selectionPath(_ node: ConnectionSidebarNode) -> [ConnectionSidebarNode]? {
            if node.item.id == selectedID { return [node] }
            for child in node.children { if let path = selectionPath(child) { return [node] + path } }
            return nil
        }
        if revealMovedSelection, let selectedID, nodes[selectedID] != nil, let path = roots.lazy.compactMap(selectionPath).first {
            for ancestor in path.dropLast() {
                outline.expandItem(ancestor)
                if !filtering { expanded.insert(ancestor.item.id) }
            }
        }
        if let selectedID, let node = nodes[selectedID], outline.row(forItem: node) >= 0 {
            outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: node)), byExtendingSelection: false)
        } else { outline.deselectAll(nil) }
    }
    private var selectedNode: ConnectionSidebarNode? { outline.item(atRow: outline.selectedRow) as? ConnectionSidebarNode }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? ConnectionSidebarNode)?.children.count ?? roots.count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? ConnectionSidebarNode)?.children ?? roots)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? ConnectionSidebarNode)?.item.id.isContainer == true }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? ConnectionSidebarNode else { return nil }
        let value = node.item, cell = NSTableCellView()
        let text = NSTextField(labelWithString: value.title); text.font = .systemFont(ofSize: 12)
        text.lineBreakMode = .byTruncatingTail; text.maximumNumberOfLines = 1
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let symbol: String
        switch value.id {
        case .openSessions: symbol = "rectangle.on.rectangle"
        case .allConnections: symbol = "network"
        case .folder: symbol = "folder.fill"
        case .connection: symbol = "terminal"
        case .session: symbol = "circle.fill"
        }
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        if let state = value.state {
            icon.contentTintColor = state == .connected ? .systemGreen : (state == .connecting || state == .switching) ? .systemOrange : .secondaryLabelColor
        } else { icon.contentTintColor = value.color.map(SearchColorSettings.color) ?? .secondaryLabelColor }
        for child in [icon, text] { child.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(child) }
        cell.textField = text; cell.imageView = icon
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14), icon.heightAnchor.constraint(equalToConstant: 14),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5), text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2)
        ])
        let title: String
        if case .folder(let path) = value.id { title = ConnectionFolder.displayPath(path) } else { title = value.title }
        cell.toolTip = ([title] + value.values.dropFirst()).joined(separator: "\n")
        cell.setAccessibilityLabel(cell.toolTip)
        return cell
    }
    func outlineViewSelectionDidChange(_ notification: Notification) { if !rebuilding { updateDetails() } }
    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !rebuilding, !filtering, let node = notification.userInfo?["NSObject"] as? ConnectionSidebarNode else { return }
        expanded.insert(node.item.id)
        for child in node.children where expanded.contains(child.item.id) { outline.expandItem(child) }
    }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !rebuilding, !filtering, let node = notification.userInfo?["NSObject"] as? ConnectionSidebarNode else { return }
        expanded.remove(node.item.id)
    }
    private func updateDetails() {
        let item = selectedNode?.item, values = item?.values ?? []
        for (index, field) in fields.enumerated() {
            field.stringValue = values.indices.contains(index) ? values[index] : ""
            field.toolTip = field.stringValue
        }
        detailRows.isHidden = values.isEmpty; placeholder.isHidden = !values.isEmpty
        if displayedDetailID != item?.id {
            detailScroll.contentView.scroll(to: .zero); detailScroll.reflectScrolledClipView(detailScroll.contentView)
            displayedDetailID = item?.id
        }
        openButton.isEnabled = item.map { !$0.id.isContainer } ?? false
        propertiesButton.isEnabled = item?.profileID != nil
    }
    @objc private func openSelected() {
        guard let workspace, let id = selectedNode?.item.id else { return }
        switch id {
        case .connection(let id): workspace.connectionActions.connect([id])
        case .session(let id):
            guard let owner = SessionMoveCoordinator.shared.registeredWorkspaces.first(where: { $0.store === workspace.store && $0.session(id) != nil }) else { reload(); return }
            owner.select(id); owner.window?.makeKeyAndOrderFront(nil)
        default: break
        }
    }
    private func editSelected() {
        guard let workspace, let node = selectedNode else { return }
        let id: UUID?
        switch node.item.id {
        case .connection(let value): id = value
        case .session(let value):
            let session = SessionMoveCoordinator.shared.registeredWorkspaces.filter { $0.store === workspace.store }.compactMap { $0.session(value) }.first
            id = session.flatMap { ConnectionSidebarItem.session($0, catalog: workspace.store.value).profileID }
        default: id = nil
        }
        if let id { _ = workspace.connectionActions.edit(id) }
    }

    func makeContextMenu(row: Int) -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        guard let workspace else { return menu }
        guard row >= 0, let node = outline.item(atRow: row) as? ConnectionSidebarNode else {
            outline.deselectAll(nil)
            menu.addItem(ActionMenuItem(toolText("管理连接…", "Manage connections…")) { [weak workspace] in workspace?.onManageConnections?() })
            return menu
        }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        switch node.item.id {
        case .connection(let id):
            workspace.connectionActions.populate(menu, ids: [id])
            let copy = ActionMenuItem(toolText("复制地址", "Copy address")) { [weak workspace] in
                guard let profile = workspace?.store.value.connections.first(where: { $0.id == id }) else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(profile.username)@\(profile.host.contains(":") ? "[" + profile.host + "]" : profile.host):\(profile.port)", forType: .string)
            }
            menu.insertItem(copy, at: min(3, menu.numberOfItems))
        case .session(let id):
            let store = workspace.store
            func owner() -> SessionWindowController? {
                SessionMoveCoordinator.shared.registeredWorkspaces.first { $0.store === store && $0.session(id) != nil }
            }
            guard let initial = owner(), let session = initial.session(id) else { return menu }
            let generation = session.inputGeneration
            func add(_ title: String, enabled: Bool = true, requireGeneration: Bool = true,
                     action: @escaping (SessionWindowController, SSHSession) -> Void) {
                let item = ActionMenuItem(title) {
                    guard let current = owner(), current.acceptsCommandRouting, let target = current.session(id),
                          !requireGeneration || target.inputGeneration == generation else { return }
                    action(current, target)
                }
                item.isEnabled = enabled; menu.addItem(item)
            }
            add(toolText("定位会话", "Reveal session"), requireGeneration: false) { current, _ in
                current.select(id); current.window?.makeKeyAndOrderFront(nil)
            }
            add(L10n.text("workspace.duplicate_session"), enabled: initial.canMove(id)) { current, _ in
                guard current.canMove(id) else { return }; _ = current.duplicateTab(id)
            }
            menu.addItem(.separator())
            add(L10n.text("common.reconnect"), enabled: initial.allowsConnections && !session.isClosing) { current, target in
                guard !target.isClosing else { return }; current.reconnect(id)
            }
            add(L10n.text("workspace_menu_definition.disconnect"), enabled: session.canDisconnect) { current, target in
                guard target.canDisconnect else { return }; current.disconnect(id)
            }
            add(L10n.text("workspace_menu_definition.rename_tab"), enabled: !session.isClosing) { current, target in
                guard !target.isClosing else { return }; current.renameTab(id)
            }
            if ConnectionSidebarItem.session(session, catalog: store.value).profileID != nil {
                add(toolText("连接属性…", "Connection properties…")) { current, target in
                    guard let profileID = ConnectionSidebarItem.session(target, catalog: store.value).profileID else { return }
                    _ = current.connectionActions.edit(profileID)
                }
            }
            menu.addItem(.separator())
            add(L10n.text("workspace.close_current"), enabled: initial.canCloseTab(id)) { current, _ in
                guard current.canCloseTab(id) else { return }; current.closeTab(id)
            }
        case .folder, .openSessions, .allConnections:
            let expanded = outline.isItemExpanded(node), id = node.item.id
            menu.addItem(ActionMenuItem(expanded ? toolText("折叠", "Collapse") : toolText("展开", "Expand")) { [weak self] in
                guard let self, let current = self.nodes[id] else { return }
                if expanded { self.outline.collapseItem(current) } else { self.outline.expandItem(current) }
            })
            menu.addItem(ActionMenuItem(toolText("管理连接…", "Manage connections…")) { [weak workspace] in workspace?.onManageConnections?() })
        }
        return menu
    }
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
