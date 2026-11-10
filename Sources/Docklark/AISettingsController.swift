import AppKit
import SessionCore

@MainActor
final class AISettingsController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    let store: AIStore
    private let client: AIClient
    private var draft = AIProviderConfiguration()
    private var operation: Task<Void, Never>?
    private var ticket = UUID()
    private var isBusy = false
    let providerPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let vendorPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let advanced = NSStackView()
    private lazy var googleOAuth = GoogleCloudOAuthSettingsView(store: store)
    let protocolPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let nameField = NSTextField()
    let baseField = NSTextField()
    let endpointField = NSTextField()
    let modelField = NSComboBox()
    let keyField = NSSecureTextField()
    private let keyLabel = NSTextField(labelWithString: "API Key")
    let modelSelection = AIModelSelectionView(frame: .zero)
    private let authPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let authHeader = NSTextField()
    private let headers = NSTextView()
    private let systemPrompt = NSTextView()
    private let output = NSTextField(string: "4096")
    private let budget = NSTextField(string: "16384")
    private let timeout = NSTextField(string: "180")
    private let temperature = NSTextField()
    private let tokenField = NSPopUpButton(frame: .zero, pullsDown: false)
    private let streaming = NSButton(checkboxWithTitle: toolText("流式响应", "Streaming"), target: nil, action: nil)
    private let allowHTTP = NSButton(checkboxWithTitle: toolText("允许此端点使用 HTTP（非本机会明文传输）", "Allow HTTP for this endpoint (unencrypted off-device)"), target: nil, action: nil)
    private let defaultButton = NSButton(checkboxWithTitle: toolText("设为默认配置", "Use by default"), target: nil, action: nil)
    private let endpointLabel = NSTextField(wrappingLabelWithString: "")
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    private var controls: [NSControl] = []
    private var buttons: [NSButton] = []
    private let sidebar = ToolDocumentStack()
    private let sectionPicker = NSSegmentedControl(labels: ["供应商与模型", "Agent"], trackingMode: .selectOne, target: nil, action: nil)
    private let providerPage = NSView()
    private var agentPage: CodexSettingsView!
    private let brand = AIProviderBrandView("openai", size: 44)
    private let brandTitle = NSTextField(labelWithString: "OpenAI")
    private let brandDetail = NSTextField(labelWithString: "")

    init(store: AIStore, client: AIClient = AIClient()) {
        self.store = store; self.client = client
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 740), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = toolText("AI 供应商与模型", "AI providers and models"); window.isReleasedWhenClosed = false
        window.contentView = ToolPanelSurface(frame: NSRect(x: 0, y: 0, width: 660, height: 560))
        window.minSize = NSSize(width: 760, height: 560)
        super.init(window: window); window.delegate = self
        build(); reloadProviders(); load(nil); window.setContentSize(NSSize(width: 960, height: 800)); window.center()
        NotificationCenter.default.addObserver(self, selector: #selector(vaultWillLock), name: LocalVaultController.willLock, object: nil)
    }
    @objc private func vaultWillLock() {
        windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        window?.close()
    }
    required init?(coder: NSCoder) { fatalError("Use init(store:)") }
    private func build() {
        for preset in AIProviderPreset.all {
            vendorPicker.addItem(withTitle: preset.title); vendorPicker.lastItem?.image = AIProviderBrandView.icon(preset.id)
        }
        vendorPicker.target = self; vendorPicker.action = #selector(vendorChanged)
        providerPicker.target = self; providerPicker.action = #selector(providerChanged)
        protocolPicker.addItems(withTitles: AIProtocolKind.allCases.map(\.title)); protocolPicker.target = self; protocolPicker.action = #selector(protocolChanged)
        authPicker.addItems(withTitles: [toolText("协议默认", "Protocol default"), "Bearer", "x-api-key", "x-goog-api-key", toolText("自定义 Header", "Custom header"), toolText("无需认证", "No authentication")])
        tokenField.addItems(withTitles: AIChatTokenField.allCases.map(\.rawValue))
        modelField.usesDataSource = false; modelField.completes = true; modelField.placeholderString = "留空自动选择；聊天中可切换已勾选模型"
        func label(_ title: String) -> NSTextField { let view = NSTextField(labelWithString: title); view.font = .systemFont(ofSize: 11); view.textColor = .secondaryLabelColor; return view }
        func editor(_ text: NSTextView, height: CGFloat) -> NSScrollView {
            text.isRichText = false; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
            text.isHorizontallyResizable = false; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
            let scroll = NSScrollView(); scroll.documentView = text; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
            scroll.heightAnchor.constraint(equalToConstant: height).isActive = true; return scroll
        }
        let add = ActionButton("添加供应商") { [weak self] in self?.addProviderMenu() }; add.identifier = .init("Docklark.AI.Settings.AddProvider")
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        add.imagePosition = .imageLeading
        let duplicate = ActionButton("复制连接") { [weak self] in
            guard let self, var value = try? readProvider() else { return }
            value.id = UUID(); value.secretReference = UUID(); value.name += " 副本"; draft = value
            nameField.stringValue = value.name; providerPicker.selectItem(at: 0); defaultButton.state = .off; updateBrand()
        }
        let remove = ActionButton("删除连接") { [weak self] in self?.remove() }
        let fetch = ActionButton("获取模型列表") { [weak self] in self?.fetchModels() }
        let test = ActionButton("测试连接") { [weak self] in self?.testConnection() }
        let save = ActionButton("连接并保存") { [weak self] in self?.save() }; save.identifier = .init("Docklark.AI.Settings.Save")
        buttons = [add, duplicate, remove, fetch, test, save]
        sidebar.orientation = .vertical; sidebar.alignment = .leading; sidebar.spacing = 7
        let sidebarScroll = NSScrollView(); sidebarScroll.documentView = sidebar; sidebarScroll.hasVerticalScroller = true; sidebarScroll.drawsBackground = false
        sidebar.translatesAutoresizingMaskIntoConstraints = false; sidebar.widthAnchor.constraint(equalTo: sidebarScroll.contentView.widthAnchor).isActive = true
        let left = NSStackView(views: [label("已保存的连接"), sidebarScroll, add, NSStackView(views: [duplicate, remove])]); left.orientation = .vertical; left.alignment = .leading; left.spacing = 12; left.distribution = .fill
        for child in left.arrangedSubviews { child.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true }
        left.widthAnchor.constraint(equalToConstant: 202).isActive = true
        brandTitle.font = .systemFont(ofSize: 22, weight: .semibold); brandDetail.font = .systemFont(ofSize: 11); brandDetail.textColor = .secondaryLabelColor
        let names = NSStackView(views: [brandTitle, brandDetail]); names.orientation = .vertical; names.alignment = .leading; names.spacing = 5
        let heading = NSStackView(views: [brand, names, NSView()]); heading.spacing = 14
        let addModel = ActionButton("添加模型") { [weak self] in
            guard let self else { return }
            statusLabel.stringValue = modelSelection.addModel(modelField.stringValue) ? "模型已加入列表并勾选，保存后即可在聊天中切换。" : "请输入有效的对话模型 ID。"
        }
        addModel.identifier = .init("Docklark.AI.Settings.AddModel")
        let modelRow = NSStackView(views: [modelField, fetch, addModel]); modelRow.spacing = 8
        modelField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let note = NSTextField(wrappingLabelWithString: "选择供应商、填入 Key，获取并勾选需要的模型。聊天切换模型时不必重复配置 Key。")
        note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabelColor
        let keyNote = NSTextField(wrappingLabelWithString: toolText("Key 与自定义认证头保存在 Docklark 本地加密凭据库；请求使用系统网络代理。", "Keys and custom authentication headers are stored in the Docklark encrypted vault. Requests use the system network proxy."))
        keyNote.font = .systemFont(ofSize: 10); keyNote.textColor = .secondaryLabelColor
        keyField.setAccessibilityLabel("API Key"); modelField.setAccessibilityLabel("模型 ID"); nameField.setAccessibilityLabel("配置名称")
        keyLabel.font = .systemFont(ofSize: 11); keyLabel.textColor = .secondaryLabelColor
        let connection = aiSettingsCard("连接", views: [label("供应商"), vendorPicker, label("配置名称"), nameField, keyLabel, keyField, keyNote])
        let models = aiSettingsCard("模型", views: [label("默认模型"), modelRow, modelSelection, defaultButton])
        advanced.orientation = .vertical; advanced.alignment = .leading; advanced.spacing = 8; advanced.isHidden = true
        let rows: [(String, NSView)] = [("协议", protocolPicker), ("API 根地址", baseField), ("认证方式", authPicker), ("自定义认证头名称", authHeader), ("完整端点覆盖（可空）", endpointField), ("自定义请求头 JSON · 加密库", editor(headers, height: 75)), ("附加系统提示词", editor(systemPrompt, height: 90)), ("最大输出 Token", output), ("Chat 输出字段（官方端点自动选择）", tokenField), ("超时（秒）", timeout), ("温度（留空使用模型默认）", temperature)]
        for (title, control) in rows {
            advanced.addArrangedSubview(label(title)); advanced.addArrangedSubview(control); control.widthAnchor.constraint(equalTo: advanced.widthAnchor).isActive = true; control.setAccessibilityLabel(title)
        }
        for control in [streaming, allowHTTP] { advanced.addArrangedSubview(control) }
        advanced.addArrangedSubview(endpointLabel); endpointLabel.font = .systemFont(ofSize: 10); endpointLabel.textColor = .secondaryLabelColor
        endpointLabel.widthAnchor.constraint(equalTo: advanced.widthAnchor).isActive = true
        let disclosure = ActionButton("高级连接选项…") { [weak self] in self?.advanced.isHidden.toggle() }
        googleOAuth.onAuthorized = { [weak self] in self?.fetchModels() }
        let form = ToolDocumentStack(views: [heading, note, connection, googleOAuth, models, disclosure, advanced]); form.orientation = .vertical; form.alignment = .leading; form.spacing = 14
        form.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 14, right: 4)
        for child in form.arrangedSubviews { child.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -8).isActive = true }
        let scroll = NSScrollView(); scroll.documentView = form; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        form.translatesAutoresizingMaskIntoConstraints = false; form.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        statusLabel.font = .systemFont(ofSize: 11); statusLabel.maximumNumberOfLines = 3; statusLabel.isSelectable = true
        let bottom = NSStackView(views: [test, NSView(), save]); bottom.spacing = 10
        let right = NSStackView(views: [scroll, statusLabel, bottom]); right.orientation = .vertical; right.alignment = .leading; right.spacing = 10; right.distribution = .fill
        for child in right.arrangedSubviews { child.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true }
        let split = NSStackView(views: [left, aiSettingsDivider(), right]); split.spacing = 18; split.distribution = .fill
        left.heightAnchor.constraint(equalTo: split.heightAnchor).isActive = true; right.heightAnchor.constraint(equalTo: split.heightAnchor).isActive = true
        pin(split, to: providerPage)
        agentPage = CodexSettingsView(store: store)
        let agentDocument = ToolDocumentStack(views: [agentPage]); agentDocument.orientation = .vertical; agentDocument.alignment = .leading
        agentDocument.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 16, right: 6)
        agentPage.widthAnchor.constraint(equalTo: agentDocument.widthAnchor, constant: -12).isActive = true
        let agentScroll = NSScrollView(); agentScroll.documentView = agentDocument; agentScroll.hasVerticalScroller = true; agentScroll.drawsBackground = false
        agentScroll.identifier = .init("Docklark.AI.Settings.AgentPage")
        agentDocument.translatesAutoresizingMaskIntoConstraints = false; agentDocument.widthAnchor.constraint(equalTo: agentScroll.contentView.widthAnchor).isActive = true
        let pages = NSView(); pin(providerPage, to: pages); pin(agentScroll, to: pages); agentScroll.isHidden = true
        self.agentScroll = agentScroll
        let title = NSTextField(labelWithString: "AI 工作台"); title.font = .systemFont(ofSize: 22, weight: .semibold)
        let subtitle = NSTextField(labelWithString: "管理模型连接与 Agent，让助手融入当前终端。 "); subtitle.font = .systemFont(ofSize: 12); subtitle.textColor = .secondaryLabelColor
        sectionPicker.selectedSegment = 0; sectionPicker.target = self; sectionPicker.action = #selector(sectionChanged); sectionPicker.identifier = .init("Docklark.AI.Settings.Sections")
        let root = NSStackView(views: [title, subtitle, sectionPicker, pages]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 12; root.distribution = .fill
        pages.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
        pages.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        pin(root, to: window!.contentView!, inset: 20)
        controls = [vendorPicker, providerPicker, protocolPicker, nameField, baseField, endpointField, modelField, keyField, addModel, authPicker, authHeader, output, tokenField, budget, timeout, temperature, streaming, allowHTTP, defaultButton]
        for field in [nameField, baseField, endpointField, authHeader, output, budget, timeout, temperature] { field.delegate = self }
    }
    private var agentScroll: NSScrollView!
    @objc private func sectionChanged() {
        let agent = sectionPicker.selectedSegment == 1; providerPage.isHidden = agent; agentScroll.isHidden = !agent
        if agent { agentPage.refresh() }
    }
    private func addProviderMenu() {
        let menu = NSMenu()
        for (index, preset) in AIProviderPreset.all.enumerated() {
            let item = ActionMenuItem(preset.title) { [weak self] in
                guard let self else { return }; load(nil); vendorPicker.selectItem(at: index); vendorChanged()
            }
            item.image = AIProviderBrandView.icon(preset.id); item.identifier = .init("Docklark.AI.Settings.New." + preset.id); menu.addItem(item)
        }
        if let button = buttons.first { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button) }
    }
    private func updateBrand() {
        let index = vendorPicker.indexOfSelectedItem
        let preset = AIProviderPreset.all.indices.contains(index) ? AIProviderPreset.all[index] : AIProviderPreset.all.last!
        brand.brandID = preset.id; brandTitle.stringValue = nameField.stringValue.isEmpty ? preset.title : nameField.stringValue
        brandDetail.stringValue = preset.id == "custom" ? "自定义服务 · 可在高级选项设置协议与地址" : preset.title + " · " + AIProtocolKind.allCases[protocolPicker.indexOfSelectedItem].title
    }
    private func reloadProviders(selected: UUID? = nil) {
        providerPicker.removeAllItems(); providerPicker.addItem(withTitle: toolText("新配置", "New configuration"))
        for provider in store.configuration.providers {
            let item = NSMenuItem(title: provider.name + (provider.id == store.configuration.defaultProviderID ? " ★" : ""), action: nil, keyEquivalent: "")
            item.representedObject = provider.id; providerPicker.menu?.addItem(item)
        }
        if let item = providerPicker.itemArray.first(where: { $0.representedObject as? UUID == selected }) { providerPicker.select(item) }
        sidebar.arrangedSubviews.forEach { sidebar.removeArrangedSubview($0); $0.removeFromSuperview() }
        for provider in store.configuration.providers {
            let row = ActionButton(provider.name + (provider.id == store.configuration.defaultProviderID ? " · 默认" : "")) { [weak self] in self?.load(provider.id) }
            row.image = AIProviderBrandView.icon(AIProviderPreset.inferred(provider).id, size: 24); row.imagePosition = .imageLeading
            row.font = .systemFont(ofSize: 12, weight: provider.id == selected ? .semibold : .regular)
            row.setButtonType(.pushOnPushOff); row.state = provider.id == selected ? .on : .off
            row.identifier = .init("Docklark.AI.Settings.Provider." + provider.id.uuidString)
            sidebar.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: sidebar.widthAnchor).isActive = true
        }
        if store.configuration.providers.isEmpty { let empty = NSTextField(wrappingLabelWithString: "还没有连接。点击下方添加供应商。"); empty.textColor = .secondaryLabelColor; sidebar.addArrangedSubview(empty); empty.widthAnchor.constraint(equalTo: sidebar.widthAnchor).isActive = true }
    }
    @objc private func providerChanged() { load(providerPicker.selectedItem?.representedObject as? UUID) }
    private func load(_ id: UUID?) {
        operation?.cancel(); ticket = UUID(); let current = ticket
        draft = id.flatMap { id in store.configuration.providers.first { $0.id == id } } ?? AIProviderConfiguration()
        googleOAuth.configure(draft)
        nameField.stringValue = draft.name; baseField.stringValue = draft.baseURL; endpointField.stringValue = draft.endpointOverride
        modelField.stringValue = draft.model; modelField.removeAllItems(); keyField.stringValue = ""; headers.string = "{}"
        modelSelection.configure(store.cachedModelIDs(for: draft), selected: Set(draft.enabledModels ?? ([draft.model] + (store.modelLibrary.recent[draft.id.uuidString] ?? [])).filter { !$0.isEmpty }), windows: draft.modelContextWindows ?? [:], detected: store.modelLibrary.capacities?[draft.id.uuidString] ?? [:])
        protocolPicker.selectItem(at: AIProtocolKind.allCases.firstIndex(of: draft.kind)!)
        let preset = AIProviderPreset.inferred(draft)
        let vendor = AIProviderPreset.all.firstIndex(where: { $0.id == preset.id }) ?? 0
        vendorPicker.selectItem(at: vendor); advanced.isHidden = preset.id != "custom"; updateBrand()
        keyField.isHidden = draft.kind == .ollama; keyLabel.isHidden = keyField.isHidden; keyField.placeholderString = "填入 API Key，然后获取模型列表"
        authPicker.selectItem(at: AIAuthentication.allCases.firstIndex(of: draft.authentication)!)
        authHeader.stringValue = draft.authenticationHeader; systemPrompt.string = draft.systemPrompt
        output.stringValue = String(draft.maxOutputTokens); budget.stringValue = String(draft.inputBudget)
        tokenField.selectItem(at: AIChatTokenField.allCases.firstIndex(of: draft.chatTokenField)!)
        timeout.stringValue = String(Int(draft.timeout)); temperature.stringValue = draft.temperature.map(String.init(describing:)) ?? ""
        streaming.state = draft.streaming ? .on : .off; allowHTTP.state = draft.allowHTTP ? .on : .off
        defaultButton.state = store.configuration.defaultProviderID == draft.id || store.configuration.providers.isEmpty ? .on : .off
        reloadProviders(selected: id); updateEndpoint(); statusLabel.stringValue = store.error ?? ""
        guard id != nil else { setBusy(false); return }
        let provider = draft; setBusy(true)
        statusLabel.stringValue = toolText("正在读取本地加密凭据库；请在提示时输入主密码…", "Reading the encrypted vault; enter your master password when prompted…")
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let secrets = try await store.credentials(for: provider)
                guard ticket == current, !Task.isCancelled else { return }
                keyField.stringValue = secrets.apiKey
                let data = try JSONSerialization.data(withJSONObject: secrets.headers, options: [.prettyPrinted, .sortedKeys])
                headers.string = String(decoding: data, as: UTF8.self); statusLabel.stringValue = ""; setBusy(false)
            } catch { guard ticket == current else { return }; statusLabel.stringValue = AIError.storageUnavailable.localizedDescription; setBusy(false); buttons.last?.isEnabled = false }
        }
    }
    @objc private func vendorChanged() {
        let index = vendorPicker.indexOfSelectedItem
        guard AIProviderPreset.all.indices.contains(index) else { return }
        let preset = AIProviderPreset.all[index]
        if preset.id == "custom" { advanced.isHidden = false; updateBrand(); return }
        let kind = preset.kind
        protocolPicker.selectItem(at: AIProtocolKind.allCases.firstIndex(of: kind)!)
        baseField.stringValue = preset.baseURL; endpointField.stringValue = ""
        nameField.stringValue = vendorPicker.titleOfSelectedItem ?? "AI"
        modelField.stringValue = ""; keyField.stringValue = ""; headers.string = "{}"
        modelSelection.configure([], selected: [], windows: [:], detected: [:])
        authPicker.selectItem(at: 0); temperature.stringValue = ""; keyField.isHidden = kind == .ollama; keyLabel.isHidden = keyField.isHidden
        advanced.isHidden = true; updateBrand(); updateEndpoint()
    }
    @objc private func protocolChanged() {
        let kind = AIProtocolKind.allCases[protocolPicker.indexOfSelectedItem]
        if AIProtocolKind.allCases.contains(where: { $0.defaultBaseURL == baseField.stringValue }) { baseField.stringValue = kind.defaultBaseURL }
        if AIProtocolKind.allCases.contains(where: { $0.title == nameField.stringValue }) || nameField.stringValue == "OpenAI" { nameField.stringValue = kind.title }
        updateEndpoint()
    }
    func controlTextDidChange(_ obj: Notification) { updateBrand(); updateEndpoint() }
    private func updateEndpoint() {
        if let provider = try? readProvider(validate: false), let url = try? AIWireProtocol.endpoint(provider) {
            endpointLabel.stringValue = toolText("最终请求地址：", "Request URL: ") + url.absoluteString
            let officialChat = provider.kind == .openAIChat && url.host?.lowercased() == "api.openai.com"
            tokenField.isEnabled = !isBusy && !officialChat
            if officialChat { tokenField.selectItem(at: AIChatTokenField.allCases.firstIndex(of: .maxCompletionTokens)!) }
        } else { endpointLabel.stringValue = toolText("请填写有效的 API 地址。", "Enter a valid API URL.") }
    }
    private func readProvider(validate: Bool = true, requireModel: Bool = true) throws -> AIProviderConfiguration {
        var value = draft
        value.name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if AIProviderPreset.all.indices.contains(vendorPicker.indexOfSelectedItem) { value.brandID = AIProviderPreset.all[vendorPicker.indexOfSelectedItem].id }
        value.kind = AIProtocolKind.allCases[protocolPicker.indexOfSelectedItem]
        value.baseURL = baseField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        value.endpointOverride = endpointField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        value.model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var enabled = modelSelection.selected
        if !value.model.isEmpty, !modelSelection.catalog.contains(value.model) { enabled.insert(value.model) }
        if !enabled.isEmpty {
            if !enabled.contains(value.model) { value.model = enabled.sorted().first! }
            value.enabledModels = enabled.sorted()
        } else if requireModel && !modelSelection.catalog.isEmpty { throw AIError.toolDenied("请至少勾选一个模型。") }
        value.modelContextWindows = modelSelection.windows.isEmpty ? nil : modelSelection.windows
        value.authentication = AIAuthentication.allCases[authPicker.indexOfSelectedItem]; value.authenticationHeader = authHeader.stringValue
        value.systemPrompt = systemPrompt.string; value.maxOutputTokens = Int(output.stringValue) ?? 0
        value.chatTokenField = AIChatTokenField.allCases[tokenField.indexOfSelectedItem]
        value.inputBudget = Int(budget.stringValue) ?? 0; value.timeout = Double(timeout.stringValue) ?? 0
        if temperature.stringValue.isEmpty { value.temperature = nil }
        else { guard let entered = Double(temperature.stringValue) else { throw AIError.invalidConfiguration }; value.temperature = entered }
        value.streaming = streaming.state == .on; value.allowHTTP = allowHTTP.state == .on
        if validate { try value.validate(requireModel: requireModel) }; return value
    }
    private func readCredentials() throws -> AICredentials {
        guard let dictionary = try JSONSerialization.jsonObject(with: Data((headers.string.isEmpty ? "{}" : headers.string).utf8)) as? [String: String] else { throw AIError.invalidConfiguration }
        let value = AICredentials(apiKey: keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), headers: dictionary)
        try value.validate(); return value
    }
    private func setBusy(_ busy: Bool) {
        isBusy = busy
        controls.forEach { $0.isEnabled = !busy }; buttons.forEach { $0.isEnabled = !busy }
        headers.isEditable = !busy; systemPrompt.isEditable = !busy
        updateEndpoint()
        if store.error != nil { buttons.last?.isEnabled = false }
    }
    private func run(_ action: @escaping @MainActor () async throws -> String) {
        operation?.cancel(); setBusy(true); ticket = UUID(); let current = ticket
        statusLabel.stringValue = toolText("正在处理…", "Working…")
        operation = Task { [weak self] in
            guard let self else { return }
            do { try Task.checkCancellation(); let result = try await action(); guard current == ticket, !Task.isCancelled else { return }; statusLabel.stringValue = result }
            catch { guard current == ticket else { return }; statusLabel.stringValue = (error as? AIError)?.localizedDescription ?? AIError.storageUnavailable.localizedDescription }
            setBusy(false)
        }
    }
    private func capture(requireModel: Bool = true) -> (AIProviderConfiguration, AICredentials)? {
        do { return (try readProvider(requireModel: requireModel), try readCredentials()) }
        catch { statusLabel.stringValue = AIError.invalidConfiguration.localizedDescription; return nil }
    }
    private func save() {
        if !modelSelection.catalog.isEmpty, modelSelection.selected.isEmpty, modelSelection.catalog.contains(modelField.stringValue) { statusLabel.stringValue = "请至少勾选一个模型。"; return }
        guard let (draftProvider, credentials) = capture(requireModel: false) else { return }; let makeDefault = defaultButton.state == .on
        guard draftProvider.model.isEmpty || AIModelDescriptor(id: draftProvider.model).isConversation else { statusLabel.stringValue = "请选择对话模型；图片、语音与嵌入模型不适用于此助手。"; return }
        run { [self] in
            var provider = draftProvider
            if provider.model.isEmpty {
                statusLabel.stringValue = "正在获取可用模型…"
                let catalogCredentials = try await store.catalogCredentials(for: provider, fallback: credentials)
                let models = try await client.modelCatalog(provider: provider, credentials: catalogCredentials).filter(\.isConversation)
                guard !models.isEmpty else { throw AIError.invalidConfiguration }
                let recent = store.modelLibrary.recent[provider.id.uuidString] ?? []
                let preferred = recent + ["gpt-6.1-terra", "gpt-6-sol", "gpt-5-mini", "claude-sonnet-4-5", "gemini-3.8-flash", "gemini-2.5-flash"]
                provider.model = preferred.first(where: { id in models.contains { $0.id == id } }) ?? models.first(where: { $0.toolSupport == true })?.id ?? models[0].id
                try store.cacheCatalog(models, providerID: provider.id)
            }
            if provider.enabledModels == nil { provider.enabledModels = [provider.model] }
            try await validateConnection(provider, credentials: credentials)
            try await store.save(provider, credentials: credentials, makeDefault: makeDefault)
            modelField.stringValue = provider.model
            draft = store.configuration.providers.first { $0.id == provider.id } ?? provider; reloadProviders(selected: draft.id)
            modelSelection.configure(store.cachedModelIDs(for: draft), selected: Set(draft.enabledModels ?? [draft.model]), windows: draft.modelContextWindows ?? [:], detected: store.modelLibrary.capacities?[draft.id.uuidString] ?? [:])
            return toolText("连接正常，已保存；在聊天输入区可以随时切换模型。", "Connected and saved; switch models from the chat composer.")
        }
    }
    private func remove() {
        let id = draft.id
        guard store.configuration.providers.contains(where: { $0.id == id }), confirm(toolText("删除 AI 配置", "Delete AI configuration"), draft.name, accept: toolText("删除", "Delete")) else { return }
        run { [self] in try await store.remove(id); reloadProviders(); return toolText("配置已删除；聊天记录保留。", "Configuration deleted; conversations retained.") }
    }
    private func fetchModels() {
        guard let (provider, credentials) = capture(requireModel: false) else { return }
        run { [self] in
            let catalogCredentials = try await store.catalogCredentials(for: provider, fallback: credentials)
            let catalog = try await client.modelCatalog(provider: provider, credentials: catalogCredentials).filter(\.isConversation)
            let models = catalog.map(\.id)
            try store.cacheCatalog(catalog, providerID: provider.id)
            let entered = modelField.stringValue
            modelField.removeAllItems(); modelField.addItems(withObjectValues: models); modelField.stringValue = entered
            if entered.isEmpty, !models.isEmpty {
                modelField.stringValue = models.first(where: { $0 == "gpt-6.1-terra" }) ?? models[0]
            }
            var checked = modelSelection.selected
            if checked.isEmpty, !modelField.stringValue.isEmpty { checked.insert(modelField.stringValue) }
            modelSelection.configure(models, selected: checked, windows: modelSelection.windows, detected: store.modelLibrary.capacities?[provider.id.uuidString] ?? [:])
            return "已获取 \(models.count) 个模型，请勾选需要在聊天中使用的模型后保存。"
        }
    }
    private func validateConnection(_ provider: AIProviderConfiguration, credentials: AICredentials) async throws {
        var test = provider; test.maxOutputTokens = min(test.maxOutputTokens, 1024)
        var finished = false
        for try await event in client.stream(provider: test, credentials: credentials, messages: [.init(role: .user, text: "Reply briefly with OK.")], system: "You are testing an API connection.") {
            if case .finished(.stop) = event { finished = true }
        }
        guard finished else { throw AIError.incompleteResponse }
    }
    private func testConnection() {
        guard let (provider, credentials) = capture() else { return }
        run { [self] in
            var test = provider; test.maxOutputTokens = min(test.maxOutputTokens, 512)
            var finished = false
            for try await event in client.stream(provider: test, credentials: credentials, messages: [.init(role: .user, text: "Reply briefly with OK.")], system: "You are testing an API connection.") {
                if case .finished(.stop) = event { finished = true }
            }
            guard finished else { throw AIError.incompleteResponse }
            return toolText("已收到完整模型响应，连接正常。", "Received a complete model response; connection succeeded.")
        }
    }
    func windowWillClose(_ notification: Notification) { googleOAuth.cancelPending(); ticket = UUID(); operation?.cancel(); operation = nil; keyField.stringValue = ""; headers.string = "{}"; agentPage.cancelPending() }
    func present(showAgents: Bool = false) { load(store.configuration.defaultProviderID); sectionPicker.selectedSegment = showAgents ? 1 : 0; sectionChanged(); showWindow(nil); window?.makeKeyAndOrderFront(nil) }
}
