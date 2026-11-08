import AppKit
import SessionCore

struct AIModelLibrary: Codable {
    var models: [String: [String]] = [:]
    var recent: [String: [String]] = [:]
    var favorites: [String: [String]] = [:]
    var capacities: [String: [String: Int]]?
}

@MainActor
final class AIModelChooser: NSObject, NSSearchFieldDelegate, NSPopoverDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let store: AIStore
    let client: AIClient
    private let providers = NSPopUpButton()
    private let search = NSSearchField()
    private let models = NSComboBox()
    private let filter = NSSegmentedControl(labels: ["全部", "最近", "收藏"], trackingMode: .selectOne, target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private var task: Task<Void, Never>?
    private var alert: NSAlert?
    private var requestID = UUID()
    private var closed = false
    private var popover: NSPopover?
    private let list = AIModelListTable()
    private var listed: [String] = []
    private var inlineCompletion: (((UUID, String)?) -> Void)?
    private var inlineChoice: (UUID, String)?
    private var manual: NSButton?
    private var selectedProvider: AIProviderConfiguration? { store.configuration.providers.first { $0.id == providers.selectedItem?.representedObject as? UUID } }
    init(store: AIStore, client: AIClient) { self.store = store; self.client = client }
    func chooseInline(provider: AIProviderConfiguration?, anchor: NSView, completion: @escaping ((UUID, String)?) -> Void) {
        inlineCompletion = completion
        for item in store.configuration.providers {
            let entry = NSMenuItem(title: item.name, action: nil, keyEquivalent: ""); entry.representedObject = item.id; providers.menu?.addItem(entry)
            if item.id == provider?.id { providers.select(entry) }
        }
        providers.target = self; providers.action = #selector(providerChanged)
        providers.identifier = .init("Docklark.AI.Models.Provider")
        search.placeholderString = "搜索或输入模型 ID"; search.delegate = self
        search.identifier = .init("Docklark.AI.Models.Search"); search.setAccessibilityLabel("搜索模型")
        search.target = self; search.action = #selector(commitSearch)
        models.stringValue = provider?.model ?? ""
        filter.selectedSegment = 0; filter.target = self; filter.action = #selector(changed)
        list.delegate = self; list.dataSource = self; list.rowHeight = 30; list.headerView = nil; list.style = .fullWidth
        list.identifier = .init("Docklark.AI.Models.List"); list.setAccessibilityLabel("可用 AI 模型")
        let column = NSTableColumn(identifier: .init("model")); column.width = 330; list.addTableColumn(column)
        list.target = self; list.action = #selector(commitTable); list.onChoose = { [weak self] in self?.commitTable() }
        let scroll = NSScrollView(); scroll.documentView = list; scroll.hasVerticalScroller = true
        scroll.heightAnchor.constraint(equalToConstant: 240).isActive = true
        let refresh = ActionButton("刷新模型") { [weak self] in self?.fetch() }; refresh.controlSize = .small; refresh.identifier = .init("Docklark.AI.Models.Refresh")
        let custom = ActionButton("使用输入的模型 ID") { [weak self] in self?.commitSearch() }; custom.controlSize = .small; manual = custom
        let actions = NSStackView(views: [custom, NSView(), refresh]); actions.spacing = 5
        status.font = .systemFont(ofSize: 10); status.textColor = .secondaryLabelColor
        let root = NSStackView(views: [providers, search, filter, scroll, actions, status]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 8; root.distribution = .fill
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        let controller = NSViewController(); controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 400)); pin(root, to: controller.view, inset: 12)
        let popover = NSPopover(); self.popover = popover; popover.behavior = .transient; popover.delegate = self; popover.contentViewController = controller
        reload(); popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        controller.view.window?.makeFirstResponder(search)
        if selectedProvider.map({ store.modelIDs(for: $0).count <= 1 }) == true { fetch() }
    }
    @objc private func commitSearch() {
        let entered = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        commit(entered.isEmpty ? models.stringValue : entered)
    }
    @objc private func commitTable() { if listed.indices.contains(list.selectedRow) { commit(listed[list.selectedRow]) } }
    private func commit(_ name: String) {
        guard var provider = selectedProvider, !name.isEmpty else { return }
        guard AIModelDescriptor(id: name).isConversation else { status.stringValue = "请选择对话模型；图片、音频和嵌入模型不可用于此对话。"; return }
        provider.model = name
        guard provider.enabledModels?.contains(name) != false else { status.stringValue = "请先在供应商设置中勾选此模型。"; return }
        guard (try? provider.validate()) != nil else { return }
        inlineChoice = (provider.id, name); popover?.performClose(nil)
    }
    func popoverDidClose(_ notification: Notification) {
        closed = true; requestID = UUID(); task?.cancel()
        let completion = inlineCompletion; inlineCompletion = nil; popover = nil
        completion?(inlineChoice)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.moveDown(_:)), !listed.isEmpty { list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false); list.window?.makeFirstResponder(list); return true }
        return false
    }
    func numberOfRows(in tableView: NSTableView) -> Int { listed.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let name = listed[row]
        let label = NSTextField(labelWithString: name)
        let check = NSImageView()
        if name == models.stringValue { check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "当前模型") }
        check.widthAnchor.constraint(equalToConstant: 13).isActive = true
        label.font = .systemFont(ofSize: 12); label.lineBreakMode = .byTruncatingMiddle
        let favorite = selectedProvider.map { store.modelLibrary.favorites[$0.id.uuidString]?.contains(name) == true } ?? false
        let pin = ActionButton(favorite ? "取消收藏模型" : "收藏模型") { [weak self] in
            guard let self, let provider = selectedProvider else { return }
            do { try store.favoriteModel(name, providerID: provider.id); reload() } catch { status.stringValue = error.localizedDescription }
        }
        pin.image = NSImage(systemSymbolName: favorite ? "star.fill" : "star", accessibilityDescription: nil); pin.imagePosition = .imageOnly; pin.isBordered = false; pin.setAccessibilityLabel(pin.title + " " + name)
        pin.widthAnchor.constraint(equalToConstant: 24).isActive = true
        let root = NSStackView(views: [check, label, NSView(), pin]); root.spacing = 4
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return root
    }
    func choose(provider: AIProviderConfiguration?, window: NSWindow, completion: @escaping ((UUID, String)?) -> Void) {
        for item in store.configuration.providers {
            let entry = NSMenuItem(title: item.name, action: nil, keyEquivalent: ""); entry.representedObject = item.id; providers.menu?.addItem(entry)
            if item.id == provider?.id { providers.select(entry) }
        }
        providers.target = self; providers.action = #selector(providerChanged)
        search.placeholderString = "搜索模型"; search.delegate = self
        models.usesDataSource = false; models.completes = true; models.stringValue = provider?.model ?? ""
        models.setAccessibilityLabel("模型 ID"); filter.selectedSegment = 0; filter.target = self; filter.action = #selector(changed)
        let refresh = ActionButton("刷新列表") { [weak self] in self?.fetch() }
        let favorite = ActionButton("收藏／取消收藏") { [weak self] in
            guard let self, let provider = selectedProvider else { return }
            do { try store.favoriteModel(models.stringValue, providerID: provider.id); reload() }
            catch { status.stringValue = error.localizedDescription }
        }
        let root = NSStackView(views: [providers, search, filter, models, NSStackView(views: [refresh, favorite]), status])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 10
        root.frame = NSRect(x: 0, y: 0, width: 440, height: 210)
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalToConstant: 440).isActive = true }
        let alert = NSAlert(); self.alert = alert; alert.messageText = "选择模型"; alert.informativeText = "Key 按供应商保存。可以搜索，也可以直接输入模型 ID。"
        alert.accessoryView = root; alert.addButton(withTitle: "使用模型"); alert.addButton(withTitle: "取消")
        reload()
        if selectedProvider.map({ store.modelIDs(for: $0).count <= 1 }) == true { fetch() }
        // A sheet returns to the main run loop: model discovery and Keychain callbacks
        // must remain runnable while this picker is visible.
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            var choice: (UUID, String)?
            if response == .alertFirstButtonReturn, var selected = selectedProvider {
                selected.model = models.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if (try? selected.validate()) != nil, AIModelDescriptor(id: selected.model).isConversation { choice = (selected.id, selected.model) }
            }
            closed = true; requestID = UUID(); task?.cancel(); self.alert = nil
            completion(choice)
        }
    }
    func close() {
        closed = true; requestID = UUID(); task?.cancel()
        if let popover { popover.performClose(nil); return }
        if let alert, let parent = alert.window.sheetParent { parent.endSheet(alert.window, returnCode: .cancel) }
        alert?.window.orderOut(nil)
    }
    @objc private func providerChanged() {
        requestID = UUID(); task?.cancel(); models.stringValue = selectedProvider?.model ?? ""
        reload(); if selectedProvider.map({ store.modelIDs(for: $0).count <= 1 }) == true { fetch() }
    }
    @objc private func changed() { reload() }
    func controlTextDidChange(_ obj: Notification) { reload() }
    private func reload() {
        guard let provider = selectedProvider else { return }
        let id = provider.id.uuidString
        let list = filter.selectedSegment == 1 ? store.modelLibrary.recent[id] ?? [] : filter.selectedSegment == 2 ? store.modelLibrary.favorites[id] ?? [] : store.modelIDs(for: provider)
        let entered = models.stringValue
        listed = list.filter { provider.enabledModels?.contains($0) != false && (search.stringValue.isEmpty || $0.localizedCaseInsensitiveContains(search.stringValue)) }
        models.removeAllItems(); models.addItems(withObjectValues: listed)
        models.stringValue = entered
        self.list.reloadData()
        manual?.isHidden = search.stringValue.isEmpty || listed.contains(search.stringValue)
        status.stringValue = "\(listed.count) 个模型 · 自定义模型需验证工具能力"
    }
    private func fetch() {
        guard let provider = selectedProvider else { return }; task?.cancel(); requestID = UUID(); let ticket = requestID
        status.stringValue = "正在读取钥匙串；如系统弹窗，请允许 Docklark…"
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let credentials = try await store.catalogCredentials(for: provider)
                guard !closed, requestID == ticket, !Task.isCancelled else { return }
                status.stringValue = "正在获取模型…"
                let list = try await client.modelCatalog(provider: provider, credentials: credentials)
                guard !closed, requestID == ticket, !Task.isCancelled else { return }
                try store.cacheCatalog(list, providerID: provider.id); reload()
            } catch { if !closed, requestID == ticket, !Task.isCancelled { status.stringValue = error.localizedDescription + " 可重试或手动填写模型。" } }
        }
    }
}

@MainActor
private final class AIModelListTable: NSTableView {
    var onChoose: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onChoose?(); return }
        super.keyDown(with: event)
    }
}
