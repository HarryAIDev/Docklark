import AppKit
import SessionCore

@MainActor
private final class CatalogGroupNode: NSObject {
    let path: String?
    let title: String
    let favorites: Bool
    var children: [CatalogGroupNode] = []
    init(path: String?, title: String, favorites: Bool = false) {
        self.path = path; self.title = title; self.favorites = favorites
    }
}

@MainActor
final class CatalogManagerController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate,
    NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate, NSMenuDelegate, NSWindowDelegate {
    enum Kind { case connections, commands }
    let kind: Kind
    let store: CatalogStore
    var onConnect: ((ConnectionProfile) -> Void)?
    private var isClosed = false
    weak var embeddedHost: NSView?
    private var isPresented: Bool { window?.isVisible == true || embeddedHost?.window?.isVisible == true }
    lazy var connectionActions = ConnectionActions(store: store,
        canPerform: { [weak self] in self.map { !$0.isClosed } ?? false },
        onConnect: { [weak self] in self?.onConnect?($0) })
    private let search = NSSearchField()
    private let table = NSTableView()
    private let outline = NSOutlineView()
    private let status = label("", small: true)
    private var profiles: [ConnectionProfile] = []
    private var commands: [QuickCommand] = []
    private var roots: [CatalogGroupNode] = []
    private var folderNodes: [String: CatalogGroupNode] = [:]
    private var folder: String?
    private var favoritesOnly = false
    private var rebuilding = false
    private var favoriteButton: NSButton!
    private var editButton: NSButton!
    private var duplicateButton: NSButton!
    private var removeButton: NSButton!
    private var connectButton: NSButton!
    private var upButton: NSButton!
    private var downButton: NSButton!
    private var removeGroupButton: NSButton?
    private var moveGroupButton: NSButton?
    private var batchButton: NSButton?
    private var keyManager: SSHKeyManagerController?
    private var archiveTask: Task<Void, Never>?
    private var archiveButtons: [NSButton] = []
    lazy var commandArchiveController: QuickCommandArchiveController = {
        let controller = QuickCommandArchiveController(store: store, canPerform: { [weak self] in
            self.map { !$0.isClosed && $0.isPresented } ?? false
        })
        controller.onWorkingChanged = { [weak self] working in
            self?.archiveButtons.forEach { $0.isEnabled = !working }
        }
        controller.onImported = { [weak self] ids in
            guard let self else { return }
            folder = nil; search.stringValue = ""; reload()
            let selected = Set(ids)
            table.selectRowIndexes(IndexSet(commands.indices.filter { selected.contains(commands[$0].id) }), byExtendingSelection: false)
        }
        return controller
    }()
    var requestCommandGroupName: @MainActor (String?) -> String? = CommandGroupDialogs.name
    var chooseCommandGroup: ([String], String, String, String) -> String? = { CommandGroupDialogs.destination($0, title: $1, detail: $2, accept: $3) }
    var confirmEmptyCommandGroupDeletion: (String) -> Bool = {
        confirm(L10n.text("command_groups.delete_title", CommandGroup.displayName($0)), L10n.text("command_groups.delete_empty"), accept: L10n.text("common.delete"))
    }
    var confirmCommandDeletion: (Int) -> Bool = {
        confirm(L10n.plural("catalog_manager_controller.delete_selected_entries", count: $0), L10n.text("command_groups.delete_commands"), accept: L10n.text("common.delete"))
    }

    init(kind: Kind, store: CatalogStore) {
        self.kind = kind; self.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window); window.isReleasedWhenClosed = false
        window.title = kind == .connections ? L10n.text("common.connection_manager") : L10n.text("catalog_manager_controller.quick_command_manager")
        window.minSize = NSSize(width: 1000, height: 420)
        search.placeholderString = L10n.text(kind == .connections ? "catalog_manager_controller.search_names_folders_hosts_usernames_or_notes" : "command_groups.search"); search.delegate = self
        let columns: [(String, String, CGFloat)] = kind == .connections
            ? [("name", L10n.text("common.name"), 160), ("host", L10n.text("common.host"), 180), ("username", L10n.text("common.username"), 130),
               ("protocol", L10n.text("catalog_manager_controller.protocol"), 55), ("port", L10n.text("common.port"), 65), ("group", L10n.text("common.folder"), 140),
               ("status", toolText("状态", "Status"), 100), ("notes", L10n.text("catalog_manager_controller.notes"), 200), ("modified", L10n.text("common.modified"), 150), ("favorite", L10n.text("common.favorites"), 60)]
            : [("name", L10n.text("common.name"), 160), ("group", L10n.text("common.group"), 130), ("detail", L10n.text("catalog_manager_controller.command"), 330), ("mode", L10n.text("common.send_mode"), 150)]
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title; column.width = width; column.minWidth = 40
            if kind == .connections, !["protocol", "status"].contains(id) { column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true) }
            if kind == .commands {
                column.resizingMask = id == "detail" ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
                if id == "detail" { column.minWidth = 140 }
            }
            table.addTableColumn(column)
            if kind == .connections { column.isHidden = !["name", "host", "group", "status"].contains(id) }
        }
        if kind == .connections {
            table.tableColumn(withIdentifier: .init("host"))?.title = toolText("地址 / 账户", "Address / account")
            table.tableColumn(withIdentifier: .init("host"))?.width = 320
            table.tableColumn(withIdentifier: .init("group"))?.width = 160
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true; table.rowHeight = 28
        table.identifier = NSUserInterfaceItemIdentifier("Docklark.CatalogEntries")
        table.target = self; table.doubleAction = #selector(doubleClick)
        table.columnAutoresizingStyle = .sequentialColumnAutoresizingStyle
        table.menu = NSMenu(); table.menu?.delegate = self
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true; scroll.documentView = table
        let add = ToolActionButton(L10n.text("catalog_manager_controller.new")) { [weak self] in self?.add() }
        editButton = ToolActionButton(L10n.text("catalog_manager_controller.properties")) { [weak self] in self?.edit() }
        duplicateButton = ToolActionButton(L10n.text("common.duplicate")) { [weak self] in self?.duplicate() }
        removeButton = ToolActionButton(L10n.text("common.delete")) { [weak self] in self?.remove() }
        upButton = ToolActionButton(L10n.text("catalog_manager_controller.move_up")) { [weak self] in self?.move(-1) }
        downButton = ToolActionButton(L10n.text("catalog_manager_controller.move_down")) { [weak self] in self?.move(1) }
        favoriteButton = ToolActionButton(kind == .connections ? L10n.text("catalog_manager_controller.add_to_favorites") : L10n.text("command_groups.rename")) { [weak self] in self?.extra() }
        connectButton = ToolActionButton(kind == .connections ? L10n.text("common.connect") : L10n.text("catalog_manager_controller.edit_command")) { [weak self] in self?.doubleClick() }
        var primaryViews: [NSView] = kind == .connections
            ? [ConnectionNewButton(createConnection: { [weak self] in self?.add() }, createFolder: { [weak self] in self?.addFolder() })]
            : [add]
        primaryViews += [editButton, duplicateButton, removeButton, upButton, downButton]
        if kind == .connections { primaryViews.append(favoriteButton) }
        primaryViews.append(connectButton)
        let buttons = NSStackView(views: primaryViews)
        if kind == .connections { for button in [duplicateButton, removeButton, upButton, downButton, favoriteButton] { button?.isHidden = true } }
        let more = ToolActionButton(toolText("更多…", "More…")) { [weak self] in self?.showMoreActions() }
        buttons.addArrangedSubview(more)
        buttons.spacing = 5
        let importButton = ToolActionButton(L10n.text(kind == .commands ? "command_archive.import" : "catalog_manager_controller.import")) { [weak self] in
            guard let self else { return }
            if kind == .commands { commandArchiveController.importCommands() } else { importConnections() }
        }
        let exportButton = ToolActionButton(L10n.text(kind == .commands ? "command_archive.export" : "common.export")) { [weak self] in
            guard let self else { return }
            if kind == .commands { commandArchiveController.exportCommands() } else { exportConnections() }
        }
        archiveButtons = [importButton, exportButton]
        let tools = NSStackView(views: kind == .connections ? [
            ToolActionButton(L10n.text("catalog_manager_controller.rename_folder")) { [weak self] in self?.renameFolder() },
            ToolActionButton(L10n.text("catalog_manager_controller.delete_folder")) { [weak self] in self?.removeFolder() },
            ToolActionButton(L10n.text("catalog_manager_controller.move_to_folder")) { [weak self] in self?.moveToFolder() },
            importButton, exportButton,
            ToolActionButton(L10n.text("catalog_manager_controller.key_manager")) { [weak self] in self?.manageKeys() },
            ToolActionButton(L10n.text("catalog_manager_controller.clear_sorting")) { [weak self] in self?.table.sortDescriptors = [] }
        ] : [])
        if kind == .commands {
            let addGroup = ToolActionButton(L10n.text("command_groups.new")) { [weak self] in self?.addCommandGroup() }
            let removeGroup = ToolActionButton(L10n.text("command_groups.delete")) { [weak self] in self?.removeCommandGroup() }
            let moveGroup = ToolActionButton(L10n.text("command_groups.move")) { [weak self] in self?.moveToCommandGroup() }
            addGroup.identifier = NSUserInterfaceItemIdentifier("Docklark.CommandGroup.Add")
            favoriteButton.identifier = NSUserInterfaceItemIdentifier("Docklark.CommandGroup.Rename")
            removeGroup.identifier = NSUserInterfaceItemIdentifier("Docklark.CommandGroup.Remove")
            moveGroup.identifier = NSUserInterfaceItemIdentifier("Docklark.CommandGroup.Move")
            removeGroupButton = removeGroup; moveGroupButton = moveGroup
            importButton.identifier = .init("Docklark.Commands.Import")
            exportButton.identifier = .init("Docklark.Commands.Export")
            importButton.toolTip = L10n.text("command_archive.import_description")
            exportButton.toolTip = L10n.text("command_archive.export_tooltip")
            [addGroup, favoriteButton!, removeGroup, moveGroup, importButton, exportButton].forEach { tools.addArrangedSubview($0) }
        }
        tools.spacing = 6
        if kind == .connections {
            tools.arrangedSubviews.forEach { $0.isHidden = true }
            let batch = ToolActionButton(toolText("批量属性…", "Batch properties…")) { [weak self] in guard let self else { return }; ConnectionBehaviorEditor.batch(selectedIDs, catalog: store) }
            batchButton = batch; tools.addArrangedSubview(batch)
            tools.addArrangedSubview(ToolActionButton(toolText("从模板新建…", "New from template…")) { [weak self] in self?.newFromTemplate() })
            tools.addArrangedSubview(ToolActionButton(toolText("显示列…", "Columns…")) { [weak self] in self?.showColumns() })
            let folderColor = ToolActionButton(toolText("目录颜色…", "Folder color…")) { [weak self] in self?.showFolderColors() }
            folderColor.identifier = .init("Docklark.Folder.Color"); tools.addArrangedSubview(folderColor)
        }
        let sidebar = NSScrollView(); sidebar.hasVerticalScroller = true; sidebar.documentView = outline
        let folderColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder")); folderColumn.width = 195
        outline.addTableColumn(folderColumn); outline.outlineTableColumn = folderColumn
        outline.headerView = nil; outline.dataSource = self; outline.delegate = self; outline.rowHeight = 28
        outline.style = .sourceList
        // Override the source-list material while retaining its row layout and selection.
        outline.backgroundColor = .controlBackgroundColor
        sidebar.drawsBackground = true; sidebar.backgroundColor = .controlBackgroundColor
        sidebar.contentView.drawsBackground = true; sidebar.contentView.backgroundColor = .controlBackgroundColor
        if kind == .connections { outline.menu = NSMenu(); outline.menu?.delegate = self }
        outline.identifier = NSUserInterfaceItemIdentifier("Docklark.CatalogGroups")
        let root = NSView(); window.contentView = root
        for view in [search, buttons, tools, sidebar, scroll, status] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12), search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            buttons.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), buttons.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            buttons.trailingAnchor.constraint(lessThanOrEqualTo: search.trailingAnchor),
            tools.topAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 6), tools.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            tools.heightAnchor.constraint(equalToConstant: 28),
            tools.trailingAnchor.constraint(lessThanOrEqualTo: search.trailingAnchor),
            sidebar.topAnchor.constraint(equalTo: tools.bottomAnchor, constant: 8), sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 210),
            sidebar.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: sidebar.topAnchor), scroll.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: search.leadingAnchor), status.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10), status.heightAnchor.constraint(equalToConstant: 20)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(catalogChanged(_:)), name: CatalogStore.changed, object: store)
        NotificationCenter.default.addObserver(self, selector: #selector(runtimeSessionsChanged), name: SSHSession.lifecycleChanged, object: nil)
        window.delegate = self
        reload(); window.center(); fitCommandColumns()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override func showWindow(_ sender: Any?) { isClosed = false; super.showWindow(sender) }
    func windowWillClose(_ notification: Notification) {
        isClosed = true; archiveTask?.cancel()
        if kind == .commands { commandArchiveController.cancel() }
    }
    func windowDidResize(_ notification: Notification) { fitCommandColumns() }
    private func fitCommandColumns() {
        guard kind == .commands, let scroll = table.enclosingScrollView else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        guard scroll.contentView.bounds.width > 0 else { return }
        table.setFrameSize(NSSize(width: scroll.contentView.bounds.width, height: table.frame.height))
        table.sizeToFit()
    }
    @objc private func catalogChanged(_ notification: Notification) { reload() }
    @objc private func runtimeSessionsChanged() { if kind == .connections { table.reloadData() } }
    private var selectedProfiles: [ConnectionProfile] { table.selectedRowIndexes.compactMap { profiles.indices.contains($0) ? profiles[$0] : nil } }
    private var selectedIDs: Set<UUID> {
        kind == .connections ? Set(selectedProfiles.map(\.id)) : Set(table.selectedRowIndexes.compactMap { commands.indices.contains($0) ? commands[$0].id : nil })
    }
    func reload() {
        let ids = selectedIDs
        rebuilding = true
        let expanded = Set(folderNodes.filter { outline.isItemExpanded($0.value) }.keys)
        folderNodes = [:]
        if kind == .connections {
            roots = [CatalogGroupNode(path: nil, title: L10n.text("catalog_manager_controller.all_connections")), CatalogGroupNode(path: nil, title: L10n.text("common.favorites_2"), favorites: true)]
            for path in store.value.allConnectionFolders {
                folderNodes[path] = CatalogGroupNode(path: path, title: "📁 " + (path == "默认" ? L10n.text("folder.default") : ConnectionFolder.leaf(of: path)))
            }
            for path in store.value.allConnectionFolders {
                guard let node = folderNodes[path] else { continue }
                if let parent = ConnectionFolder.parent(of: path), let parentNode = folderNodes[parent] { parentNode.children.append(node) }
                else { roots.append(node) }
            }
        } else {
            roots = [CatalogGroupNode(path: nil, title: L10n.text("workspace_command_controller.all_commands"))]
            for name in store.value.allCommandGroups {
                let node = CatalogGroupNode(path: name, title: CommandGroup.displayName(name))
                folderNodes[name] = node; roots.append(node)
            }
        }
        if let folder, folderNodes[folder] == nil { self.folder = nil }
        outline.reloadData()
        for path in expanded { if let node = folderNodes[path] { outline.expandItem(node) } }
        if kind == .connections, let folder {
            for path in ConnectionFolder.ancestors(of: folder) { if let node = folderNodes[path] { outline.expandItem(node) } }
        }
        let node = folder.flatMap { folderNodes[$0] } ?? roots[favoritesOnly ? 1 : 0]
        let row = outline.row(forItem: node)
        if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles = store.value.connections.filter {
            $0.matches(query) && (!favoritesOnly || $0.favorite) && (folder == nil || ConnectionFolder.contains($0.group, in: folder!))
        }
        if let sort = table.sortDescriptors.first {
            profiles.sort { a, b in
                let comparison: ComparisonResult
                if sort.key == "modified" { comparison = (a.modifiedAt ?? .distantPast).compare(b.modifiedAt ?? .distantPast) }
                else if sort.key == "port" { comparison = a.port == b.port ? .orderedSame : (a.port < b.port ? .orderedAscending : .orderedDescending) }
                else { comparison = cell(a, key: sort.key ?? "name").localizedStandardCompare(cell(b, key: sort.key ?? "name")) }
                if comparison == .orderedSame { return a.id.uuidString < b.id.uuidString }
                return comparison == (sort.ascending ? .orderedAscending : .orderedDescending)
            }
        }
        commands = store.value.commands.filter {
            (folder == nil || $0.group == folder) &&
                (query.isEmpty || [$0.name, $0.group, CommandGroup.displayName($0.group), $0.text].contains { $0.localizedCaseInsensitiveContains(query) })
        }
        table.reloadData()
        let visible = kind == .connections ? profiles.map(\.id) : commands.map(\.id)
        table.selectRowIndexes(IndexSet(visible.indices.filter { ids.contains(visible[$0]) }), byExtendingSelection: false)
        rebuilding = false; refreshButtons()
    }
    private func refreshButtons() {
        let count = selectedIDs.count
        editButton.isEnabled = count == 1; duplicateButton.isEnabled = count == 1
        removeButton.isEnabled = count > 0; connectButton.isEnabled = kind == .connections ? count > 0 : count == 1
        favoriteButton.isEnabled = kind == .connections ? count > 0 : folder != nil && folder != CommandGroup.defaultName
        removeGroupButton?.isEnabled = favoriteButton.isEnabled
        moveGroupButton?.isEnabled = count > 0
        batchButton?.isEnabled = count > 0
        if kind == .connections { favoriteButton.title = !selectedProfiles.isEmpty && selectedProfiles.allSatisfy(\.favorite) ? L10n.text("catalog_manager_controller.remove_from_favorites") : L10n.text("catalog_manager_controller.add_to_favorites") }
        upButton.isEnabled = count == 1 && table.sortDescriptors.isEmpty && search.stringValue.isEmpty
        downButton.isEnabled = upButton.isEnabled
        if kind == .commands {
            upButton.isEnabled = upButton.isEnabled && table.selectedRow > 0
            downButton.isEnabled = downButton.isEnabled && table.selectedRow < commands.count - 1
        }
        let total = kind == .connections ? profiles.count : commands.count
        status.stringValue = L10n.plural(kind == .connections ? "catalog_manager_controller.showing_items_selected_changes_affect_saved_settings_only_running" : "command_groups.status", count: total, "\(count)")
    }
    private func cell(_ item: ConnectionProfile, key: String) -> String {
        switch key {
        case "host": return "\(item.username)@\(item.host):\(item.port)"
        case "status":
            let sessions = SessionMoveCoordinator.shared.registeredWorkspaces.filter { $0.store === store }.flatMap(\.sessions).filter { $0.profile.id == item.id && $0.lastManualInvocation == nil }
            let connected = sessions.filter { $0.state == .connected }.count
            if connected > 0 { return toolText("已连接", "Connected") + (connected > 1 ? " ×\(connected)" : "") }
            if sessions.contains(where: { $0.state == .connecting }) { return toolText("连接中", "Connecting") }
            return toolText("未连接", "Not connected")
        case "username": return item.username
        case "protocol": return "SSH"
        case "port": return String(item.port)
        case "group": return ConnectionFolder.displayPath(item.group)
        case "notes": return (item.notes ?? "").replacingOccurrences(of: "\n", with: " ")
        case "favorite": return item.favorite ? "★" : ""
        case "modified": return item.modifiedAt.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? "—"
        default: return item.name
        }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { kind == .connections ? profiles.count : commands.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let key = tableColumn?.identifier.rawValue ?? "name", text: String
        if kind == .connections { guard profiles.indices.contains(row) else { return nil }; text = cell(profiles[row], key: key) }
        else {
            guard commands.indices.contains(row) else { return nil }; let item = commands[row]
            switch key {
            case "group": text = CommandGroup.displayName(item.group)
            case "detail": text = item.secretReference != nil ? toolText("敏感片段 · 内容隐藏", "Sensitive snippet · hidden") : item.text.replacingOccurrences(of: "\n", with: " ⏎ ")
            case "mode": text = (item.dangerous ? "⚠ " : "") + item.mode.title
            default: text = item.name
            }
        }
        let field = label(text); field.toolTip = text; return field
    }
    func tableViewSelectionDidChange(_ notification: Notification) { if !rebuilding { refreshButtons() } }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { if !rebuilding { reload() } }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? CatalogGroupNode)?.children.count ?? roots.count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? CatalogGroupNode)?.children ?? roots)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? CatalogGroupNode).map { !$0.children.isEmpty } ?? false }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? CatalogGroupNode else { return nil }
        guard kind == .connections, let path = node.path else { return label(node.title) }
        return FolderColorStyle.label(node.title, color: store.value.connectionFolderColor(for: path))
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !rebuilding, let node = outline.item(atRow: outline.selectedRow) as? CatalogGroupNode else { return }
        folder = node.path; favoritesOnly = node.favorites; reload()
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === outline.menu {
            if outline.clickedRow >= 0 { outline.selectRowIndexes(IndexSet(integer: outline.clickedRow), byExtendingSelection: false) }
            menu.removeAllItems(); menu.autoenablesItems = false
            guard let folder else { return }
            let color = NSMenuItem(title: toolText("目录颜色", "Folder color"), action: nil, keyEquivalent: "")
            color.submenu = makeFolderColorMenu(for: folder); menu.addItem(color)
            menu.addItem(ActionMenuItem(L10n.text("catalog_manager_controller.rename_folder")) { [weak self] in self?.renameFolder() })
            menu.addItem(ActionMenuItem(L10n.text("catalog_manager_controller.delete_folder")) { [weak self] in self?.removeFolder() })
            return
        }
        if table.clickedRow >= 0, !table.selectedRowIndexes.contains(table.clickedRow) { table.selectRowIndexes(IndexSet(integer: table.clickedRow), byExtendingSelection: false) }
        menu.removeAllItems(); menu.autoenablesItems = false
        if kind == .commands {
            let count = selectedIDs.count
            let entries: [(String, Bool, () -> Void)] = [
                (L10n.text("common.edit"), count == 1, { [weak self] in self?.edit() }),
                (L10n.text("common.duplicate"), count == 1, { [weak self] in self?.duplicate() }),
                (L10n.text("command_groups.move"), count > 0, { [weak self] in self?.moveToCommandGroup() }),
                (L10n.text("common.delete"), count > 0, { [weak self] in self?.remove() })
            ]
            for (title, enabled, action) in entries {
                let item = ActionMenuItem(title, action: action); item.isEnabled = enabled; menu.addItem(item)
            }
            return
        }
        connectionActions.populate(menu, ids: selectedIDs, defaultFolder: folder ?? "默认")
    }
    @objc private func doubleClick() {
        if kind == .commands { edit(); return }
        connectionActions.connect(selectedIDs)
    }
    private func showColumns() {
        let menu = NSMenu()
        for column in table.tableColumns {
            let item = ActionMenuItem(column.title) { [weak self, weak column] in guard let self, let column else { return }; column.isHidden.toggle(); table.sizeToFit() }
            item.state = column.isHidden ? .off : .on; menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: .zero, in: table)
    }
    private func showMoreActions() {
        let menu = NSMenu(); menu.autoenablesItems = false
        if kind == .connections {
            connectionActions.populate(menu, ids: selectedIDs, defaultFolder: folder ?? "默认")
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem(toolText("保存为连接模板…", "Save as connection template…")) { [weak self] in self?.saveTemplate() })
            menu.addItem(ActionMenuItem(toolText("连接行为与跳板…", "Connection behavior & jumps…")) { [weak self] in guard let self, let profile = selectedProfiles.first, selectedIDs.count == 1 else { return }; ConnectionBehaviorEditor.edit(profile, catalog: store, configuration: WorkbenchStore.forCatalog(store)) })
            menu.addItem(ActionMenuItem(L10n.text("catalog_manager_controller.import")) { [weak self] in self?.importConnections() })
            menu.addItem(ActionMenuItem(L10n.text("common.export")) { [weak self] in self?.exportConnections() })
            menu.addItem(ActionMenuItem(toolText("完整加密备份…", "Full encrypted backup…")) { [weak self] in self?.exportConnections(fullBackup: true) })
        } else {
            menu.addItem(ActionMenuItem(toolText("新建敏感片段…", "New sensitive snippet…")) { [weak self] in if let self { SensitiveSnippet.edit(store: store) } })
            if selectedIDs.count == 1, let command = commands.first(where: { selectedIDs.contains($0.id) }), command.secretReference == nil {
                menu.addItem(ActionMenuItem(toolText("转换为敏感片段…", "Convert to sensitive snippet…")) { [weak self] in if let self { SensitiveSnippet.migrate(command, store: store) } })
            }
        }
        menu.popUp(positioning: nil, at: .zero, in: table)
    }
    private func saveTemplate() {
        guard selectedProfiles.count == 1, let profile = selectedProfiles.first else { return }
        let form = WorkbenchForm(title: toolText("保存连接模板", "Save connection template"), size: NSSize(width: 620, height: 380)), name = NSTextField(string: profile.name)
        form.addRow(toolText("模板名称", "Template name"), name)
        form.body.addArrangedSubview(NSTextField(wrappingLabelWithString: toolText("仅保存用户名、认证方式、密钥引用、端口、目录、配色和连接选项；不保存主机地址、密码、跳板和转发规则。", "Save user, authentication method, key reference, port, folder, colors and connection options. Hosts, passwords, jumps and forwarding rules are excluded.")))
        form.validate = { guard !name.stringValue.isEmpty else { throw ConfigurationError("请输入名称 / Enter a name") } }
        guard form.run() else { return }
        WorkbenchStore.forCatalog(store).modify { value in var templates = value.templates ?? []; templates.append(ConnectionTemplate(name: name.stringValue, profile: profile)); value.templates = templates }
    }
    private func newFromTemplate() {
        let templates = WorkbenchStore.forCatalog(store).value.templates ?? [], menu = NSMenu()
        for template in templates {
            menu.addItem(ActionMenuItem(template.name) { [weak self] in guard let self else { return }; if let edit = ConnectionEditorController(store: store, template: template.profile()).run() { saveConnection(edit) } })
        }
        if templates.isEmpty { message(toolText("暂无连接模板", "No connection templates"), toolText("先选中连接，从“更多”保存模板。", "Select a connection and save a template from More.")); return }
        menu.popUp(positioning: nil, at: .zero, in: table)
    }
    private func connectionEditor() -> ConnectionEdit? {
        ConnectionEditorController(store: store, defaultGroup: folder ?? "默认").run()
    }
    private func add() {
        if kind == .connections { if let value = connectionEditor() { saveConnection(value) } }
        else if let value = editCommand(store: store, defaultGroup: folder ?? CommandGroup.defaultName), store.upsert(value) { reload() }
    }
    private func edit() {
        if kind == .connections, selectedProfiles.count == 1 { connectionActions.edit(selectedProfiles[0].id) }
        else if kind == .commands, selectedIDs.count == 1, commands.indices.contains(table.selectedRow),
                let value = editCommand(store: store, existing: commands[table.selectedRow]), store.upsert(value) { reload() }
    }
    private func duplicate() {
        if kind == .connections, selectedProfiles.count == 1 {
            connectionActions.duplicate(selectedProfiles[0].id)
        } else if kind == .commands, selectedIDs.count == 1, commands.indices.contains(table.selectedRow) {
            var copy = commands[table.selectedRow]; copy.id = UUID(); copy.name = String(copy.name.prefix(60)) + L10n.text("common.copy_2")
            if store.upsert(copy) { reload() }
        }
    }
    private func saveConnection(_ edit: ConnectionEdit) {
        Task { [weak self] in
            guard let self, await store.upsert(edit) else { return }
            reload()
            if edit.connectAfterSave, isPresented { onConnect?(edit.profile) }
        }
    }
    private func mutate(_ body: (inout Catalog) throws -> Void) {
        if kind == .commands {
            if store.modify(body) { reload() }
            return
        }
        do {
            let previous = store.value
            var next = previous; try body(&next)
            if !store.requiresPasswordCleanup(next) {
                if store.modify({ $0 = next }) { reload() }
                return
            }
            Task { [weak self] in
                guard let self else { return }
                if await store.modifyConnections({ catalog in
                    guard catalog == previous else { throw ConfigurationError(L10n.text("password_vault.catalog_changed")) }
                    catalog = next
                }) { reload() }
            }
        } catch { message(L10n.text("catalog_manager_controller.configuration_unchanged"), error.localizedDescription) }
    }
    private func remove() {
        let ids = selectedIDs
        guard !ids.isEmpty else { return }
        if kind == .connections { connectionActions.remove(ids); return }
        guard confirmCommandDeletion(ids.count) else { return }
        mutate { $0.commands.removeAll { ids.contains($0.id) } }
    }
    private func move(_ delta: Int) {
        guard selectedIDs.count == 1, let id = selectedIDs.first, table.sortDescriptors.isEmpty, search.stringValue.isEmpty else { return }
        mutate { catalog in
            if kind == .connections, let index = profiles.firstIndex(where: { $0.id == id }), profiles.indices.contains(index + delta),
               let a = catalog.connections.firstIndex(where: { $0.id == id }),
               let b = catalog.connections.firstIndex(where: { $0.id == profiles[index + delta].id }) { catalog.connections.swapAt(a, b) }
            else if kind == .commands, let index = commands.firstIndex(where: { $0.id == id }), commands.indices.contains(index + delta),
                    let a = catalog.commands.firstIndex(where: { $0.id == id }),
                    let b = catalog.commands.firstIndex(where: { $0.id == commands[index + delta].id }) { catalog.commands.swapAt(a, b) }
        }
    }
    private func extra() {
        let ids = selectedIDs
        if kind == .connections {
            let newValue = !selectedProfiles.allSatisfy(\.favorite)
            connectionActions.setFavorite(newValue, ids: ids)
        } else { renameCommandGroup() }
    }
    private func addCommandGroup() {
        guard let name = requestCommandGroupName(nil), store.modify({ try $0.addCommandGroup(name) }) else { return }
        folder = name.trimmingCharacters(in: .whitespacesAndNewlines); reload()
    }
    private func renameCommandGroup() {
        guard let source = folder, source != CommandGroup.defaultName,
              let name = requestCommandGroupName(source), store.modify({ try $0.renameCommandGroup(source, to: name) }) else { return }
        folder = name.trimmingCharacters(in: .whitespacesAndNewlines); reload()
    }
    private func removeCommandGroup() {
        guard let source = folder, source != CommandGroup.defaultName else { return }
        let count = store.value.commands.filter { $0.group == source }.count
        let destination: String
        if count == 0 {
            guard confirmEmptyCommandGroupDeletion(source) else { return }
            destination = CommandGroup.defaultName
        } else {
            guard let selected = chooseCommandGroup(store.value.allCommandGroups.filter { $0 != source },
                L10n.text("command_groups.delete_title", CommandGroup.displayName(source)),
                L10n.plural("command_groups.delete_detail", count: count), L10n.text("command_groups.delete_accept")) else { return }
            destination = selected
        }
        guard store.modify({ try $0.removeCommandGroup(source, movingCommandsTo: destination) }) else { return }
        folder = destination; reload()
    }
    private func moveToCommandGroup() {
        let ids = selectedIDs; guard !ids.isEmpty else { return }
        guard let destination = chooseCommandGroup(store.value.allCommandGroups, L10n.text("command_groups.move"),
            L10n.plural("command_groups.move_detail", count: ids.count), L10n.text("command_groups.move_accept")),
              store.modify({ try $0.moveCommands(ids, to: destination) }) else { return }
        reload()
    }
    private func askText(_ title: String, value: String) -> String? {
        requestConnectionFolder(title, value: value)
    }
    func makeFolderColorMenu(for path: String) -> NSMenu {
        let catalog = store.value
        let inherited = ConnectionFolder.parent(of: path).flatMap { catalog.connectionFolderColor(for: $0) }
        return FolderColorStyle.menu(value: catalog.connectionFolderColors[path], inherited: inherited) { [weak self] color in
            self?.mutate { try $0.setConnectionFolderColor(color, for: path) }
        }
    }
    private func showFolderColors() {
        guard let folder else { message(L10n.text("catalog_manager_controller.select_a_folder_in_the_sidebar_first")); return }
        makeFolderColorMenu(for: folder).popUp(positioning: nil, at: .zero, in: outline)
    }
    private func addFolder() {
        guard let path = askText(L10n.text("catalog_manager_controller.new_group_folder_2"), value: folder.map { $0 + L10n.text("catalog_manager_controller.new_group") } ?? L10n.text("catalog_manager_controller.new_group_2")) else { return }
        mutate { try $0.addConnectionFolder(path) }
        if store.value.allConnectionFolders.contains(path) { folder = path; favoritesOnly = false; reload() }
    }
    private func renameFolder() {
        guard let folder else { message(L10n.text("catalog_manager_controller.select_a_folder_in_the_sidebar_first")); return }
        if let name = askText(L10n.text("catalog_manager_controller.rename_move_entire_folder"), value: folder) {
            mutate { try $0.renameConnectionFolder(folder, to: name) }
            if store.value.allConnectionFolders.contains(name) { self.folder = name; reload() }
        }
    }
    private func removeFolder() {
        guard let folder else { message(L10n.text("catalog_manager_controller.select_a_folder_in_the_sidebar_first")); return }
        guard confirm(L10n.text("catalog_manager_controller.delete_folder_2", "\(folder)"), L10n.text("catalog_manager_controller.subfolders_will_also_be_removed_connections_will_be_preserved"), accept: L10n.text("catalog_manager_controller.delete_folder_keep_connections")) else { return }
        mutate { try $0.removeConnectionFolder(folder) }
    }
    private func moveToFolder() {
        connectionActions.move(selectedIDs, defaultFolder: folder ?? "默认")
    }
    private func importConnections() {
        guard archiveTask == nil else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = L10n.text("connection_backup.import_description")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        runArchiveOperation(failureTitle: L10n.text("catalog_manager_controller.import_failed_original_configuration_unchanged")) { [self] in
            let data = try await Task.detached(priority: .userInitiated) {
                try SSHKeyLibrary.readRegularFile(url, maximumBytes: EncryptedConnectionArchive.maximumImportBytes)
            }.value
            try checkArchiveOperation()
            let contents: ConnectionBackupContents
            if EncryptedConnectionArchive.isEncrypted(data) {
                var retrying = false
                var decoded: ConnectionBackupContents?
                while decoded == nil {
                    try checkArchiveOperation()
                    guard let passphrase = ConnectionImportDialogs.passphrase(retrying: retrying) else { return }
                    do {
                        decoded = try await Task.detached(priority: .userInitiated) {
                            try EncryptedConnectionArchive.open(data, passphrase: passphrase)
                        }.value
                    } catch ConnectionBackupError.cannotDecrypt { retrying = true }
                    catch ConnectionBackupError.emptyPassphrase { retrying = true }
                }
                contents = decoded!
            } else { contents = ConnectionBackupContents(archive: try ConnectionArchive.decode(data)) }
            try checkArchiveOperation()
            var detail = contents.passwords.isEmpty
                ? L10n.text("catalog_manager_controller.connections_will_not_be_opened_or_overwritten_authentication_is")
                : L10n.text("connection_backup.import_confirmation", String(contents.passwords.count))
            if contents.privateKeys != nil {
                detail += "\n" + toolText("同时恢复 \(contents.privateKeys?.count ?? 0) 个私钥、\(contents.aiProviders?.count ?? 0) 个 AI 配置及其密钥；不覆盖现有资料。", "Also restores \(contents.privateKeys?.count ?? 0) private keys and \(contents.aiProviders?.count ?? 0) AI configurations and their secrets. Existing items are preserved.")
            }
            guard confirm(L10n.plural("catalog_manager_controller.import_connections", count: contents.archive.connections.count), detail,
                          accept: L10n.text("common.import")) else { return }
            _ = await store.importConnections(contents, ifCurrent: { [weak self] in self?.isPresented == true && self?.isClosed == false })
        }
    }
    private func exportConnections(fullBackup: Bool = false) {
        guard archiveTask == nil else { return }
        let ids: Set<UUID> = fullBackup ? [] : selectedIDs
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Docklark-connections.json"
        let options = ConnectionExportOptions(panel: panel, selectedCount: ids.count, fullBackup: fullBackup)
        defer { options.clearSecrets(); panel.delegate = nil }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let includePasswords = options.isEncrypted
        let passphrase = options.passphrase.stringValue
        runArchiveOperation(failureTitle: L10n.text("common.export_failed")) { [self] in
            let snapshot: ConnectionExportSnapshot
            if includePasswords, store.passwords is LocalPasswords {
                snapshot = try await store.fullCredentialBackupSnapshot(ids: ids.isEmpty ? nil : ids)
            } else { snapshot = try await store.connectionExportSnapshot(ids: ids.isEmpty ? nil : ids, includePasswords: includePasswords) }
            try checkArchiveOperation()
            let data = try await Task.detached(priority: .userInitiated) {
                if includePasswords { return try EncryptedConnectionArchive.seal(snapshot.contents, passphrase: passphrase, version: snapshot.contents.privateKeys == nil ? 1 : 2) }
                return try snapshot.contents.archive.encoded()
            }.value
            try checkArchiveOperation()
            try SSHKeyLibrary.exportData(data, to: url)
            if includePasswords {
                var detail = L10n.text("connection_backup.export_result", String(snapshot.contents.archive.connections.count), String(snapshot.contents.passwords.count))
                if snapshot.missingPasswordCount > 0 {
                    detail += "\n" + L10n.text("connection_backup.missing_passwords", String(snapshot.missingPasswordCount))
                }
                message(L10n.text("connection_backup.export_finished"), detail)
            }
        }
    }
    private func checkArchiveOperation() throws {
        try Task.checkCancellation()
        guard !isClosed, isPresented else { throw CancellationError() }
    }
    private func runArchiveOperation(failureTitle: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard archiveTask == nil else { return }
        archiveButtons.forEach { $0.isEnabled = false }
        status.stringValue = L10n.text("connection_backup.working")
        archiveTask = Task { [weak self] in
            guard let self else { return }
            defer {
                archiveTask = nil
                archiveButtons.forEach { $0.isEnabled = true }
                reload()
            }
            do { try await work() }
            catch is CancellationError {}
            catch { if !isClosed, isPresented { message(failureTitle, error.localizedDescription) } }
        }
    }
    private func manageKeys() {
        if keyManager == nil { keyManager = SSHKeyManagerController(referencedPaths: store.value.connections.map(\.identityFile)) }
        keyManager?.referenceProvider = { [weak store] in store?.value.connections.map(\.identityFile) ?? [] }
        keyManager?.refresh(); keyManager?.showWindow(nil); keyManager?.window?.makeKeyAndOrderFront(nil)
    }
}
