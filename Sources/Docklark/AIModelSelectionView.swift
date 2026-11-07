import AppKit
import SessionCore

@MainActor
final class AIModelSelectionView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSTextFieldDelegate {
    private let table = NSTableView()
    private let search = NSSearchField()
    private let summary = NSTextField(wrappingLabelWithString: "获取模型列表后，勾选聊天中需要的模型。")
    private(set) var catalog: [String] = []
    private(set) var selected = Set<String>()
    private(set) var windows: [String: Int] = [:]
    private var detected: [String: Int] = [:]
    private var displayed: [String] = []
    func configure(_ models: [String], selected: Set<String>, windows: [String: Int], detected: [String: Int]) {
        catalog = AIModelDescriptor.conversations(models).map(\.id)
        self.selected = selected; self.windows = windows; self.detected = detected; reload()
    }
    @discardableResult
    func addModel(_ value: String) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 256, catalog.count < 10000,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              AIModelDescriptor(id: name).isConversation else { return false }
        catalog = Array(Set(catalog + [name])).sorted(); selected.insert(name)
        search.stringValue = ""; reload(); return true
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        search.placeholderString = "搜索模型"; search.delegate = self; search.identifier = .init("Docklark.AI.Settings.ModelSearch")
        let all = ActionButton("全选") { [weak self] in guard let self else { return }; selected.formUnion(displayed); reload() }
        let none = ActionButton("取消选择") { [weak self] in guard let self else { return }; selected.subtract(displayed); reload() }
        all.controlSize = .small; none.controlSize = .small
        let tools = NSStackView(views: [search, all, none]); tools.spacing = 6
        table.delegate = self; table.dataSource = self; table.rowHeight = 29; table.style = .fullWidth
        table.identifier = .init("Docklark.AI.Settings.ModelTable"); table.setAccessibilityLabel("勾选可用模型与上下文容量")
        for (id, title, width) in [("enabled", "启用", 44.0), ("name", "模型", 280.0), ("window", "上下文 Token", 155.0)] {
            let column = NSTableColumn(identifier: .init(id)); column.title = title; column.width = width; table.addTableColumn(column)
        }
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true
        scroll.heightAnchor.constraint(equalToConstant: 168).isActive = true
        summary.font = .systemFont(ofSize: 10); summary.textColor = .secondaryLabelColor
        let root = NSStackView(views: [tools, scroll, summary]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 6; root.distribution = .fill
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === search { reload() }
    }
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let name = field.identifier?.rawValue.stripPrefix("Docklark.AI.Settings.Capacity.") else { return }
        let entered = field.stringValue.trimmingCharacters(in: .whitespaces)
        if entered.isEmpty { windows[name] = nil }
        else if let value = Int(entered), (1024...4_000_000).contains(value) { windows[name] = value }
        else { field.stringValue = windows[name].map(String.init) ?? ""; summary.stringValue = "请输入 1024～4000000 的 Token 数，留空自动识别。" }
    }
    private func reload() {
        displayed = catalog.filter { search.stringValue.isEmpty || $0.localizedCaseInsensitiveContains(search.stringValue) }
        table.reloadData()
        summary.stringValue = "已勾选 \(selected.count) 个模型 · 聊天仅显示所选模型。容量优先自动识别，也可逐项填写；留空恢复自动。"
    }
    func numberOfRows(in tableView: NSTableView) -> Int { displayed.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let name = displayed[row]
        switch column?.identifier.rawValue {
        case "enabled":
            let box = ActionButton("") { [weak self] in guard let self else { return }; if selected.contains(name) { selected.remove(name) } else { selected.insert(name) }; reload() }
            box.setButtonType(.switch); box.state = selected.contains(name) ? .on : .off
            box.identifier = .init("Docklark.AI.Settings.Enabled." + name); box.setAccessibilityLabel("启用模型 " + name)
            return box
        case "window":
            let field = NSTextField(string: windows[name].map(String.init) ?? "")
            let capacity = detected[name] ?? AIContextCapacity.knownWindow(name)
            field.placeholderString = capacity.map { "自动 · " + AIContextCapacity.label($0) } ?? "自动（未提供）"
            field.identifier = .init("Docklark.AI.Settings.Capacity." + name); field.delegate = self
            field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); field.setAccessibilityLabel(name + " 上下文 Token")
            return field
        default:
            let label = NSTextField(labelWithString: name); label.font = .systemFont(ofSize: 12); label.lineBreakMode = .byTruncatingMiddle; label.toolTip = name; return label
        }
    }
}

private extension String {
    func stripPrefix(_ prefix: String) -> String? { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil }
}
