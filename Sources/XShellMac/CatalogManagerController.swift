import AppKit
import SessionCore

@MainActor
final class CatalogManagerController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    enum Kind { case connections, commands }
    let kind: Kind
    let store: CatalogStore
    var onConnect: ((ConnectionProfile) -> Void)?
    private let search = NSSearchField()
    private let table = NSTableView()
    private var profiles: [ConnectionProfile] = []
    private var commands: [QuickCommand] = []
    init(kind: Kind, store: CatalogStore) {
        self.kind = kind; self.store = store
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 500),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window); window.isReleasedWhenClosed = false
        window.title = kind == .connections ? "连接管理 · 分组 / 搜索 / 收藏" : "快捷命令管理 · 分组 / 排序"
        window.minSize = NSSize(width: 650, height: 350)
        search.placeholderString = "搜索名称、分组或内容"; search.delegate = self
        for (id, title, width) in [("name", "名称", 170.0), ("group", "分组", 120.0), ("detail", "连接 / 命令", 340.0), ("mode", "收藏 / 发送方式", 140.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width
            table.addTableColumn(column)
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 30; table.target = self; table.doubleAction = #selector(doubleClick)
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = table
        let add = ActionButton("＋ 新建") { [weak self] in self?.add() }
        let edit = ActionButton("编辑") { [weak self] in self?.edit() }
        let duplicate = ActionButton("复制") { [weak self] in self?.duplicate() }
        let remove = ActionButton("删除") { [weak self] in self?.remove() }
        let up = ActionButton("↑ 上移") { [weak self] in self?.move(-1) }
        let down = ActionButton("↓ 下移") { [weak self] in self?.move(1) }
        let primary = ActionButton(kind == .connections ? "打开连接" : "编辑命令") { [weak self] in self?.doubleClick() }
        let favorite = ActionButton(kind == .connections ? "切换收藏" : "重命名分组") { [weak self] in self?.extra() }
        let buttons = NSStackView(views: [add, edit, duplicate, remove, up, down, favorite, primary]); buttons.spacing = 6
        let note = label("修改仅影响保存的资料，不改变已经运行的连接。配置只保存在本机。", small: true)
        let root = NSView(); window.contentView = root
        for view in [search, buttons, scroll, note] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            buttons.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), buttons.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 10), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: note.topAnchor, constant: -8),
            note.leadingAnchor.constraint(equalTo: search.leadingAnchor), note.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            note.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])
        reload(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func reload() {
        let selected = selectedID
        let query = search.stringValue
        profiles = store.value.connections.filter { $0.matches(query) }
        commands = store.value.commands.filter { query.isEmpty || [$0.name, $0.group, $0.text].contains(where: { $0.localizedCaseInsensitiveContains(query) }) }
        table.reloadData()
        let ids = kind == .connections ? profiles.map(\.id) : commands.map(\.id)
        if let selected, let i = ids.firstIndex(of: selected) { table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false) }
    }
    private var selectedID: UUID? {
        let row = table.selectedRow
        if kind == .connections { return profiles.indices.contains(row) ? profiles[row].id : nil }
        return commands.indices.contains(row) ? commands[row].id : nil
    }
    func numberOfRows(in tableView: NSTableView) -> Int { kind == .connections ? profiles.count : commands.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let key = tableColumn?.identifier.rawValue ?? "name", text: String
        if kind == .connections {
            let item = profiles[row]
            switch key { case "group": text = item.group; case "detail": text = "\(item.username)@\(item.host):\(item.port)"; case "mode": text = item.favorite ? "★ 收藏" : ""; default: text = item.name }
        } else {
            let item = commands[row]
            switch key { case "group": text = item.group; case "detail": text = item.text.replacingOccurrences(of: "\n", with: " ⏎ "); case "mode": text = (item.dangerous ? "⚠ " : "") + item.mode.title; default: text = item.name }
        }
        let field = label(text); field.toolTip = text; return field
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    @objc private func doubleClick() {
        let row = table.selectedRow
        if kind == .connections, profiles.indices.contains(row) { onConnect?(profiles[row]) }
        else if kind == .commands { edit() }
    }
    private func add() {
        if kind == .connections { if let value = editConnection() { store.upsert(value) } }
        else if let value = editCommand() { store.upsert(value) }
    }
    private func edit() {
        let row = table.selectedRow
        if kind == .connections, profiles.indices.contains(row), let value = editConnection(profiles[row]) { store.upsert(value) }
        if kind == .commands, commands.indices.contains(row), let value = editCommand(commands[row]) { store.upsert(value) }
    }
    private func duplicate() {
        let row = table.selectedRow
        if kind == .connections, profiles.indices.contains(row) {
            var copy = profiles[row]; copy.id = UUID(); copy.name += " 副本"; store.upsert(copy)
        } else if kind == .commands, commands.indices.contains(row) {
            var copy = commands[row]; copy.id = UUID(); copy.name += " 副本"; store.upsert(copy)
        }
    }
    private func remove() {
        guard let id = selectedID, confirm("删除这条保存的配置？", "已打开的连接不会被断开。", accept: "删除") else { return }
        store.modify { catalog in
            if kind == .connections { catalog.connections.removeAll { $0.id == id } }
            else { catalog.commands.removeAll { $0.id == id } }
        }
    }
    private func move(_ delta: Int) {
        guard let id = selectedID else { return }
        store.modify { catalog in
            if kind == .connections, let i = catalog.connections.firstIndex(where: { $0.id == id }) { catalog.connections = Catalog.moved(catalog.connections, from: i, by: delta) }
            if kind == .commands, let i = catalog.commands.firstIndex(where: { $0.id == id }) { catalog.commands = Catalog.moved(catalog.commands, from: i, by: delta) }
        }
    }
    private func extra() {
        guard let id = selectedID else { return }
        if kind == .connections {
            store.modify { catalog in
                if let i = catalog.connections.firstIndex(where: { $0.id == id }) { catalog.connections[i].favorite.toggle() }
            }
        } else if let item = commands.first(where: { $0.id == id }) {
            let input = NSTextField(string: item.group); input.frame.size = NSSize(width: 300, height: 24)
            let alert = NSAlert(); alert.messageText = "重命名命令分组"; alert.accessoryView = input
            alert.addButton(withTitle: "修改整个分组"); alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                store.modify { catalog in
                    for i in catalog.commands.indices where catalog.commands[i].group == item.group { catalog.commands[i].group = input.stringValue }
                }
            }
        }
    }
}
