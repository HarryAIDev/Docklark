import AppKit
import SessionCore

@MainActor
private final class ConnectionFolderNode: NSObject {
    let path: String?
    let title: String
    let favorites: Bool
    var children: [ConnectionFolderNode] = []
    init(path: String?, title: String, favorites: Bool = false) {
        self.path = path; self.title = title; self.favorites = favorites
    }
}

@MainActor
final class CatalogManagerController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate,
    NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate, NSMenuDelegate {
    enum Kind { case connections, commands }
    let kind: Kind
    let store: CatalogStore
    var onConnect: ((ConnectionProfile) -> Void)?
    private let search = NSSearchField()
    private let table = NSTableView()
    private let outline = NSOutlineView()
    private let status = label("", small: true)
    private var profiles: [ConnectionProfile] = []
    private var commands: [QuickCommand] = []
    private var roots: [ConnectionFolderNode] = []
    private var folderNodes: [String: ConnectionFolderNode] = [:]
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
    private var keyManager: SSHKeyManagerController?

    init(kind: Kind, store: CatalogStore) {
        self.kind = kind; self.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window); window.isReleasedWhenClosed = false
        window.title = kind == .connections ? "连接管理" : "快捷命令管理"
        window.minSize = NSSize(width: 1000, height: 420)
        search.placeholderString = "搜索名称、目录、主机、用户名或说明"; search.delegate = self
        let columns: [(String, String, CGFloat)] = kind == .connections
            ? [("name", "名称", 160), ("host", "主机", 180), ("username", "用户名", 130),
               ("protocol", "协议", 55), ("port", "端口", 65), ("group", "目录", 140),
               ("notes", "说明", 200), ("modified", "修改时间", 150), ("favorite", "收藏", 60)]
            : [("name", "名称", 180), ("group", "分组", 140), ("detail", "命令", 500), ("mode", "发送方式", 150)]
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title; column.width = width; column.minWidth = 40
            if kind == .connections, id != "protocol" { column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true) }
            table.addTableColumn(column)
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = kind == .connections; table.rowHeight = 28
        table.target = self; table.doubleAction = #selector(doubleClick)
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.menu = NSMenu(); table.menu?.delegate = self
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.documentView = table
        let add = ActionButton("＋ 新建") { [weak self] in self?.add() }
        let dropdown = NSPopUpButton(frame: .zero, pullsDown: true)
        dropdown.addItem(withTitle: "▾")
        dropdown.menu?.addItem(ActionMenuItem("新建连接…") { [weak self] in self?.add() })
        dropdown.menu?.addItem(ActionMenuItem("新建分组 / 目录…") { [weak self] in self?.addFolder() })
        editButton = ActionButton("属性") { [weak self] in self?.edit() }
        duplicateButton = ActionButton("复制") { [weak self] in self?.duplicate() }
        removeButton = ActionButton("删除") { [weak self] in self?.remove() }
        upButton = ActionButton("↑ 上移") { [weak self] in self?.move(-1) }
        downButton = ActionButton("↓ 下移") { [weak self] in self?.move(1) }
        favoriteButton = ActionButton(kind == .connections ? "添加收藏" : "重命名分组") { [weak self] in self?.extra() }
        connectButton = ActionButton(kind == .connections ? "连接" : "编辑命令") { [weak self] in self?.doubleClick() }
        var primaryViews: [NSView] = [add]
        if kind == .connections { primaryViews.append(dropdown) }
        primaryViews += [editButton, duplicateButton, removeButton, upButton, downButton, favoriteButton, connectButton]
        let buttons = NSStackView(views: primaryViews)
        buttons.spacing = 5
        let tools = NSStackView(views: kind == .connections ? [
            ActionButton("重命名目录") { [weak self] in self?.renameFolder() },
            ActionButton("删除目录") { [weak self] in self?.removeFolder() },
            ActionButton("移动到目录…") { [weak self] in self?.moveToFolder() },
            ActionButton("导入…") { [weak self] in self?.importConnections() },
            ActionButton("导出…") { [weak self] in self?.exportConnections() },
            ActionButton("密钥管理…") { [weak self] in self?.manageKeys() },
            ActionButton("清除排序") { [weak self] in self?.table.sortDescriptors = [] }
        ] : [])
        tools.spacing = 6
        let sidebar = NSScrollView(); sidebar.hasVerticalScroller = true; sidebar.documentView = outline
        let folderColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder")); folderColumn.width = 195
        outline.addTableColumn(folderColumn); outline.outlineTableColumn = folderColumn
        outline.headerView = nil; outline.dataSource = self; outline.delegate = self; outline.rowHeight = 28
        outline.selectionHighlightStyle = .sourceList
        let root = NSView(); window.contentView = root
        for view in [search, buttons, tools, sidebar, scroll, status] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        sidebar.isHidden = kind != .connections
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12), search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            buttons.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), buttons.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            buttons.trailingAnchor.constraint(lessThanOrEqualTo: search.trailingAnchor),
            tools.topAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 6), tools.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            tools.heightAnchor.constraint(equalToConstant: kind == .connections ? 28 : 0),
            sidebar.topAnchor.constraint(equalTo: tools.bottomAnchor, constant: 8), sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: kind == .connections ? 210 : 0),
            sidebar.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: sidebar.topAnchor), scroll.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: search.leadingAnchor), status.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10), status.heightAnchor.constraint(equalToConstant: 20)
        ])
        reload(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private var selectedProfiles: [ConnectionProfile] { table.selectedRowIndexes.compactMap { profiles.indices.contains($0) ? profiles[$0] : nil } }
    private var selectedIDs: Set<UUID> {
        kind == .connections ? Set(selectedProfiles.map(\.id)) : Set(table.selectedRowIndexes.compactMap { commands.indices.contains($0) ? commands[$0].id : nil })
    }
    func reload() {
        let ids = selectedIDs
        rebuilding = true
        let expanded = Set(folderNodes.filter { outline.isItemExpanded($0.value) }.keys)
        folderNodes = [:]
        roots = [ConnectionFolderNode(path: nil, title: "所有连接"), ConnectionFolderNode(path: nil, title: "★ 收藏", favorites: true)]
        for path in store.value.allConnectionFolders {
            folderNodes[path] = ConnectionFolderNode(path: path, title: "📁 " + ConnectionFolder.leaf(of: path))
        }
        for path in store.value.allConnectionFolders {
            guard let node = folderNodes[path] else { continue }
            if let parent = ConnectionFolder.parent(of: path), let parentNode = folderNodes[parent] { parentNode.children.append(node) }
            else { roots.append(node) }
        }
        if let folder, folderNodes[folder] == nil { self.folder = nil }
        outline.reloadData()
        for path in expanded { if let node = folderNodes[path] { outline.expandItem(node) } }
        if let folder {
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
        commands = store.value.commands.filter { query.isEmpty || [$0.name, $0.group, $0.text].contains { $0.localizedCaseInsensitiveContains(query) } }
        table.reloadData()
        let visible = kind == .connections ? profiles.map(\.id) : commands.map(\.id)
        table.selectRowIndexes(IndexSet(visible.indices.filter { ids.contains(visible[$0]) }), byExtendingSelection: false)
        rebuilding = false; refreshButtons()
    }
    private func refreshButtons() {
        let count = selectedIDs.count
        editButton.isEnabled = count == 1; duplicateButton.isEnabled = count == 1
        removeButton.isEnabled = count > 0; connectButton.isEnabled = count > 0
        favoriteButton.isEnabled = count > 0
        if kind == .connections { favoriteButton.title = !selectedProfiles.isEmpty && selectedProfiles.allSatisfy(\.favorite) ? "取消收藏" : "添加收藏" }
        upButton.isEnabled = count == 1 && table.sortDescriptors.isEmpty && search.stringValue.isEmpty
        downButton.isEnabled = upButton.isEnabled
        let total = kind == .connections ? profiles.count : commands.count
        status.stringValue = "显示 \(total) 项，已选 \(count) 项。修改仅影响保存的资料；已运行的连接不会被重建。"
    }
    private func cell(_ item: ConnectionProfile, key: String) -> String {
        switch key {
        case "host": return item.host
        case "username": return item.username
        case "protocol": return "SSH"
        case "port": return String(item.port)
        case "group": return item.group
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
            case "group": text = item.group
            case "detail": text = item.text.replacingOccurrences(of: "\n", with: " ⏎ ")
            case "mode": text = (item.dangerous ? "⚠ " : "") + item.mode.title
            default: text = item.name
            }
        }
        let field = label(text); field.toolTip = text; return field
    }
    func tableViewSelectionDidChange(_ notification: Notification) { if !rebuilding { refreshButtons() } }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { if !rebuilding { reload() } }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? ConnectionFolderNode)?.children.count ?? roots.count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? ConnectionFolderNode)?.children ?? roots)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? ConnectionFolderNode).map { !$0.children.isEmpty } ?? false }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? { label((item as? ConnectionFolderNode)?.title ?? "") }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !rebuilding, let node = outline.item(atRow: outline.selectedRow) as? ConnectionFolderNode else { return }
        folder = node.path; favoritesOnly = node.favorites; reload()
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if table.clickedRow >= 0, !table.selectedRowIndexes.contains(table.clickedRow) { table.selectRowIndexes(IndexSet(integer: table.clickedRow), byExtendingSelection: false) }
        menu.removeAllItems(); menu.autoenablesItems = false
        let entries: [(String, () -> Void)] = [
            (kind == .connections ? "连接" : "编辑", { [weak self] in self?.doubleClick() }),
            ("属性…", { [weak self] in self?.edit() }), ("复制…", { [weak self] in self?.duplicate() }),
            (favoriteButton.title, { [weak self] in self?.extra() }), ("删除…", { [weak self] in self?.remove() })
        ]
        for (title, action) in entries { let item = ActionMenuItem(title, action: action); item.isEnabled = !selectedIDs.isEmpty; menu.addItem(item) }
        if kind == .connections { menu.addItem(ActionMenuItem("移动到目录…") { [weak self] in self?.moveToFolder() }) }
    }
    @objc private func doubleClick() {
        if kind == .commands { edit(); return }
        let values = selectedProfiles
        guard !values.isEmpty else { return }
        if values.count > 1, !confirm("连接所选的 \(values.count) 台主机？", "将分别打开 SSH 标签，不会广播输入。", accept: "连接") { return }
        values.forEach { onConnect?($0) }
    }
    private func connectionEditor(_ profile: ConnectionProfile? = nil, requiresPassword: Bool = false) -> ConnectionEdit? {
        ConnectionEditorController(existing: profile, defaultGroup: folder ?? "默认", groups: store.value.allConnectionFolders,
            keyReferences: store.value.connections.map(\.identityFile), requiresPassword: requiresPassword).run()
    }
    private func add() {
        if kind == .connections { if let value = connectionEditor(), store.upsert(value) { reload(); if value.connectAfterSave { onConnect?(value.profile) } } }
        else if let value = editCommand(), store.upsert(value) { reload() }
    }
    private func edit() {
        if kind == .connections, selectedProfiles.count == 1, let value = connectionEditor(selectedProfiles[0]), store.upsert(value) { reload(); if value.connectAfterSave { onConnect?(value.profile) } }
        else if kind == .commands, commands.indices.contains(table.selectedRow), let value = editCommand(commands[table.selectedRow]), store.upsert(value) { reload() }
    }
    private func duplicate() {
        if kind == .connections, selectedProfiles.count == 1 {
            var copy = selectedProfiles[0]; copy.id = UUID(); copy.name = String(copy.name.prefix(60)) + " 副本"; copy.modifiedAt = Date()
            // Never create a broken password profile by copying only its UUID. Re-enter the secret.
            if let edit = connectionEditor(copy, requiresPassword: true), store.upsert(edit) { reload(); if edit.connectAfterSave { onConnect?(edit.profile) } }
        } else if kind == .commands, commands.indices.contains(table.selectedRow) {
            var copy = commands[table.selectedRow]; copy.id = UUID(); copy.name = String(copy.name.prefix(60)) + " 副本"
            if store.upsert(copy) { reload() }
        }
    }
    private func mutate(_ body: (inout Catalog) throws -> Void) {
        do { var next = store.value; try body(&next); if store.modify({ $0 = next }) { reload() } }
        catch { message("配置未修改", error.localizedDescription) }
    }
    private func remove() {
        let ids = selectedIDs
        guard !ids.isEmpty, confirm("删除所选的 \(ids.count) 条配置？", "已打开的会话不会断开；删除连接会清理其保存的密码。", accept: "删除") else { return }
        mutate { if kind == .connections { $0.connections.removeAll { ids.contains($0.id) } } else { $0.commands.removeAll { ids.contains($0.id) } } }
    }
    private func move(_ delta: Int) {
        guard selectedIDs.count == 1, let id = selectedIDs.first, table.sortDescriptors.isEmpty, search.stringValue.isEmpty else { return }
        mutate { catalog in
            if kind == .connections, let index = profiles.firstIndex(where: { $0.id == id }), profiles.indices.contains(index + delta),
               let a = catalog.connections.firstIndex(where: { $0.id == id }),
               let b = catalog.connections.firstIndex(where: { $0.id == profiles[index + delta].id }) { catalog.connections.swapAt(a, b) }
            else if kind == .commands, let index = catalog.commands.firstIndex(where: { $0.id == id }) { catalog.commands = Catalog.moved(catalog.commands, from: index, by: delta) }
        }
    }
    private func extra() {
        let ids = selectedIDs
        if kind == .connections {
            let newValue = !selectedProfiles.allSatisfy(\.favorite)
            mutate { catalog in for index in catalog.connections.indices where ids.contains(catalog.connections[index].id) { catalog.connections[index].favorite = newValue; catalog.connections[index].modifiedAt = Date() } }
        } else if commands.indices.contains(table.selectedRow) {
            let item = commands[table.selectedRow]
            if let name = askText("重命名命令分组", value: item.group) {
                mutate { catalog in for index in catalog.commands.indices where catalog.commands[index].group == item.group { catalog.commands[index].group = name } }
            }
        }
    }
    private func askText(_ title: String, value: String) -> String? {
        let field = NSTextField(string: value); field.frame.size = NSSize(width: 420, height: 26)
        let alert = NSAlert(); alert.messageText = title; alert.accessoryView = field
        alert.informativeText = "目录使用 / 分隔，例如：正式环境/华为云。"
        alert.addButton(withTitle: "确定"); alert.addButton(withTitle: "取消"); alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
    private func addFolder() {
        guard let path = askText("新建分组 / 目录", value: folder.map { $0 + "/新分组" } ?? "新分组") else { return }
        mutate { try $0.addConnectionFolder(path) }
        if store.value.allConnectionFolders.contains(path) { folder = path; favoritesOnly = false; reload() }
    }
    private func renameFolder() {
        guard let folder else { message("请先选择左侧目录"); return }
        if let name = askText("重命名 / 移动整个目录", value: folder) {
            mutate { try $0.renameConnectionFolder(folder, to: name) }
            if store.value.allConnectionFolders.contains(name) { self.folder = name; reload() }
        }
    }
    private func removeFolder() {
        guard let folder else { message("请先选择左侧目录"); return }
        guard confirm("删除目录“\(folder)”？", "子目录也会移除，但连接不会删除：会移动到上级目录或默认目录。", accept: "删除目录，保留连接") else { return }
        mutate { try $0.removeConnectionFolder(folder) }
    }
    private func moveToFolder() {
        let ids = selectedIDs; guard !ids.isEmpty else { return }
        if let destination = askText("移动所选连接到目录", value: folder ?? "默认") { mutate { try $0.moveConnections(ids, to: destination) } }
    }
    private func importConnections() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = "导入 Docklark JSON 配置；只新增，不覆盖现有连接。密码和私钥须重新配置。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try SSHKeyLibrary.readRegularFile(url, maximumBytes: 8 * 1024 * 1024)
            let archive = try ConnectionArchive.decode(data)
            guard confirm("导入 \(archive.connections.count) 条连接？", "不会自动连接或覆盖原配置。认证方式重置为交互，密码和私钥需在属性中重新设置。", accept: "导入") else { return }
            mutate { $0 = try archive.appending(to: $0) }
        } catch { message("导入失败，原配置未修改", error.localizedDescription) }
    }
    private func exportConnections() {
        let ids = selectedIDs
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Docklark-connections.json"
        panel.message = ids.isEmpty ? "导出全部连接；不包含密码和私钥路径。" : "导出所选 \(ids.count) 条连接；不包含密码和私钥路径。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try ConnectionArchive(catalog: store.value, ids: ids.isEmpty ? nil : ids).encoded()
            try SSHKeyLibrary.exportData(data, to: url)
        } catch { message("导出失败", error.localizedDescription) }
    }
    private func manageKeys() {
        if keyManager == nil { keyManager = SSHKeyManagerController(referencedPaths: store.value.connections.map(\.identityFile)) }
        keyManager?.referenceProvider = { [weak store] in store?.value.connections.map(\.identityFile) ?? [] }
        keyManager?.refresh(); keyManager?.showWindow(nil); keyManager?.window?.makeKeyAndOrderFront(nil)
    }
}
