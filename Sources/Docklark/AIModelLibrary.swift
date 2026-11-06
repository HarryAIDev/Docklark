import AppKit
import SessionCore

struct AIModelLibrary: Codable {
    var models: [String: [String]] = [:]
    var recent: [String: [String]] = [:]
    var favorites: [String: [String]] = [:]
}

@MainActor
final class AIModelChooser: NSObject, NSSearchFieldDelegate {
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
    private var selectedProvider: AIProviderConfiguration? { store.configuration.providers.first { $0.id == providers.selectedItem?.representedObject as? UUID } }
    init(store: AIStore, client: AIClient) { self.store = store; self.client = client }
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
        models.removeAllItems(); models.addItems(withObjectValues: list.filter { search.stringValue.isEmpty || $0.localizedCaseInsensitiveContains(search.stringValue) })
        models.stringValue = entered
        status.stringValue = "工具调用：已知模型自动启用；自定义模型需验证。"
    }
    private func fetch() {
        guard let provider = selectedProvider else { return }; task?.cancel(); requestID = UUID(); let ticket = requestID
        status.stringValue = "正在读取钥匙串；如系统弹窗，请允许 Docklark…"
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let credentials = try await store.credentials(for: provider)
                guard !closed, requestID == ticket, !Task.isCancelled else { return }
                status.stringValue = "正在获取模型…"
                let list = try await client.models(provider: provider, credentials: credentials)
                guard !closed, requestID == ticket, !Task.isCancelled else { return }
                try store.cacheModels(list, providerID: provider.id); reload()
            } catch { if !closed, requestID == ticket, !Task.isCancelled { status.stringValue = error.localizedDescription + " 可重试或手动填写模型。" } }
        }
    }
}
