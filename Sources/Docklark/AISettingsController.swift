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
    let protocolPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let nameField = NSTextField()
    let baseField = NSTextField()
    let endpointField = NSTextField()
    let modelField = NSComboBox()
    let keyField = NSSecureTextField()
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

    init(store: AIStore, client: AIClient = AIClient()) {
        self.store = store; self.client = client
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 740), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = toolText("AI 供应商与模型", "AI providers and models"); window.isReleasedWhenClosed = false
        window.contentView = ToolPanelSurface(frame: NSRect(x: 0, y: 0, width: 660, height: 560))
        window.minSize = NSSize(width: 580, height: 440)
        super.init(window: window); window.delegate = self
        build(); reloadProviders(); load(nil); window.setContentSize(NSSize(width: 760, height: 740)); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(store:)") }
    private func build() {
        vendorPicker.addItems(withTitles: ["OpenAI", "Anthropic", "Gemini", "Ollama", "自定义兼容服务"])
        vendorPicker.target = self; vendorPicker.action = #selector(vendorChanged)
        providerPicker.target = self; providerPicker.action = #selector(providerChanged)
        protocolPicker.addItems(withTitles: AIProtocolKind.allCases.map(\.title)); protocolPicker.target = self; protocolPicker.action = #selector(protocolChanged)
        authPicker.addItems(withTitles: [toolText("协议默认", "Protocol default"), "Bearer", "x-api-key", "x-goog-api-key", toolText("自定义 Header", "Custom header"), toolText("无需认证", "No authentication")])
        tokenField.addItems(withTitles: AIChatTokenField.allCases.map(\.rawValue))
        modelField.usesDataSource = false; modelField.completes = true
        modelField.placeholderString = "留空自动选择可用模型；聊天中可随时切换"
        let add = ActionButton(toolText("新增", "New")) { [weak self] in self?.load(nil) }
        let duplicate = ActionButton(toolText("复制配置", "Duplicate")) { [weak self] in
            guard let self, var value = try? readProvider() else { return }
            value.id = UUID(); value.secretReference = UUID(); value.name += toolText(" 副本", " Copy"); draft = value
            nameField.stringValue = value.name; providerPicker.selectItem(at: 0); defaultButton.state = .off
        }
        let remove = ActionButton(toolText("删除", "Delete")) { [weak self] in self?.remove() }
        let fetch = ActionButton(toolText("获取模型列表", "Fetch models")) { [weak self] in self?.fetchModels() }
        let test = ActionButton(toolText("测试连接", "Test connection")) { [weak self] in self?.testConnection() }
        let save = ActionButton(toolText("连接并保存", "Connect and save")) { [weak self] in self?.save() }
        save.identifier = .init("Docklark.AI.Settings.Save")
        buttons = [add, duplicate, remove, fetch, test, save]
        let top = NSStackView(views: [providerPicker, add, duplicate, remove]); top.spacing = 8
        providerPicker.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let modelRow = NSStackView(views: [modelField, fetch]); modelRow.spacing = 8
        modelField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        func editor(_ text: NSTextView, height: CGFloat) -> NSScrollView {
            text.isRichText = false; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
            text.isHorizontallyResizable = false; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
            let scroll = NSScrollView(); scroll.documentView = text; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
            scroll.heightAnchor.constraint(equalToConstant: height).isActive = true; return scroll
        }
        let rows: [(String, NSView)] = [
            (toolText("配置名称", "Name"), nameField), (toolText("协议", "Protocol"), protocolPicker),
            (toolText("API 根地址", "API base URL"), baseField), (toolText("模型 ID", "Model ID"), modelRow),
            ("API Key", keyField), (toolText("认证方式", "Authentication"), authPicker),
            (toolText("自定义认证头名称", "Custom auth header name"), authHeader),
            (toolText("完整端点覆盖（可空）", "Full endpoint override (optional)"), endpointField),
            (toolText("自定义请求头 JSON · 钥匙串", "Extra headers JSON · Keychain"), editor(headers, height: 75)),
            (toolText("附加系统提示词", "Additional system instructions"), editor(systemPrompt, height: 90)),
            (toolText("最大输出 Token", "Maximum output tokens"), output),
            (toolText("Chat 输出字段（官方端点自动选择）", "Chat token field (automatic for official OpenAI)"), tokenField),
            (toolText("超时（秒）", "Timeout (seconds)"), timeout),
            (toolText("温度（留空使用模型默认）", "Temperature (blank: model default)"), temperature)
        ]
        let form = ToolDocumentStack(); form.orientation = .vertical; form.alignment = .leading; form.spacing = 10
        form.edgeInsets = NSEdgeInsets(top: 12, left: 4, bottom: 12, right: 4)
        advanced.orientation = .vertical; advanced.alignment = .leading; advanced.spacing = 8
        advanced.isHidden = true
        let vendorLabel = NSTextField(labelWithString: "供应商")
        let welcome = NSTextField(wrappingLabelWithString: "选择供应商并填入 Key，即可连接。模型可自动选择，也可在聊天时自由切换。")
        welcome.font = .systemFont(ofSize: 12); welcome.textColor = .secondaryLabelColor
        form.addArrangedSubview(welcome); welcome.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -8).isActive = true
        form.addArrangedSubview(vendorLabel); form.addArrangedSubview(vendorPicker)
        vendorPicker.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -8).isActive = true
        for (title, control) in rows.sorted(by: { ($0.1 === keyField ? 0 : $0.1 === modelRow ? 1 : 2) < ($1.1 === keyField ? 0 : $1.1 === modelRow ? 1 : 2) }) {
            let name = NSTextField(labelWithString: title); name.font = .systemFont(ofSize: 11); name.textColor = .secondaryLabelColor
            let section: NSStackView = control === keyField || control === modelRow ? form : advanced
            section.addArrangedSubview(name); section.addArrangedSubview(control)
            control.widthAnchor.constraint(equalTo: section.widthAnchor, constant: section === form ? -8 : 0).isActive = true
            control.setAccessibilityLabel(title)
        }
        for control in [streaming, allowHTTP] { advanced.addArrangedSubview(control) }
        form.addArrangedSubview(modelSelection); modelSelection.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -8).isActive = true
        form.addArrangedSubview(defaultButton)
        let disclosure = ActionButton("高级设置…") { [weak self] in self?.advanced.isHidden.toggle() }
        form.addArrangedSubview(disclosure); form.addArrangedSubview(advanced)
        advanced.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -8).isActive = true
        advanced.addArrangedSubview(endpointLabel)
        endpointLabel.font = .systemFont(ofSize: 11); endpointLabel.textColor = .secondaryLabelColor
        endpointLabel.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -8).isActive = true
        let note = NSTextField(wrappingLabelWithString: toolText("请求直接发送到所配置端点；使用 macOS 系统代理。Key 和自定义请求头只保存在钥匙串。测试会发送一条简短消息，不包含终端内容。", "Requests go directly to the configured endpoint using the system proxy. Keys and extra headers stay in Keychain. Testing sends a short message without terminal context."))
        note.font = .systemFont(ofSize: 11); form.addArrangedSubview(note); note.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -8).isActive = true
        let scroll = NSScrollView(); scroll.documentView = form; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        form.translatesAutoresizingMaskIntoConstraints = false
        form.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        let bottom = NSStackView(views: [test, save]); bottom.spacing = 10
        statusLabel.font = .systemFont(ofSize: 12)
        let root = NSStackView(views: [top, scroll, statusLabel, bottom]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 12
        for view in [top, scroll, statusLabel, bottom] { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: window!.contentView!, inset: 16)
        controls = [vendorPicker, providerPicker, protocolPicker, nameField, baseField, endpointField, modelField, keyField, authPicker, authHeader, output, tokenField, budget, timeout, temperature, streaming, allowHTTP, defaultButton]
        for field in [nameField, baseField, endpointField, authHeader, output, budget, timeout, temperature] { field.delegate = self }
    }
    private func reloadProviders(selected: UUID? = nil) {
        providerPicker.removeAllItems(); providerPicker.addItem(withTitle: toolText("新配置", "New configuration"))
        for provider in store.configuration.providers {
            let item = NSMenuItem(title: provider.name + (provider.id == store.configuration.defaultProviderID ? " ★" : ""), action: nil, keyEquivalent: "")
            item.representedObject = provider.id; providerPicker.menu?.addItem(item)
        }
        if let item = providerPicker.itemArray.first(where: { $0.representedObject as? UUID == selected }) { providerPicker.select(item) }
    }
    @objc private func providerChanged() { load(providerPicker.selectedItem?.representedObject as? UUID) }
    private func load(_ id: UUID?) {
        operation?.cancel(); ticket = UUID(); let current = ticket
        draft = id.flatMap { id in store.configuration.providers.first { $0.id == id } } ?? AIProviderConfiguration()
        nameField.stringValue = draft.name; baseField.stringValue = draft.baseURL; endpointField.stringValue = draft.endpointOverride
        modelField.stringValue = draft.model; modelField.removeAllItems(); keyField.stringValue = ""; headers.string = "{}"
        modelSelection.configure(store.cachedModelIDs(for: draft), selected: Set(draft.enabledModels ?? ([draft.model] + (store.modelLibrary.recent[draft.id.uuidString] ?? [])).filter { !$0.isEmpty }), windows: draft.modelContextWindows ?? [:], detected: store.modelLibrary.capacities?[draft.id.uuidString] ?? [:])
        protocolPicker.selectItem(at: AIProtocolKind.allCases.firstIndex(of: draft.kind)!)
        let vendor = draft.baseURL == draft.kind.defaultBaseURL ? (draft.kind == .anthropic ? 1 : draft.kind == .gemini ? 2 : draft.kind == .ollama ? 3 : 0) : 4
        vendorPicker.selectItem(at: vendor); advanced.isHidden = vendor != 4
        keyField.isHidden = draft.kind == .ollama; keyField.placeholderString = "填入 API Key，然后获取模型列表"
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
        statusLabel.stringValue = toolText("正在读取钥匙串；如系统弹窗，请允许 Docklark…", "Reading Keychain; allow Docklark if macOS asks…")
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
        if index == 4 { advanced.isHidden = false; return }
        let kind: AIProtocolKind = [.openAIResponses, .anthropic, .gemini, .ollama][index]
        protocolPicker.selectItem(at: AIProtocolKind.allCases.firstIndex(of: kind)!)
        baseField.stringValue = kind.defaultBaseURL; endpointField.stringValue = ""
        nameField.stringValue = vendorPicker.titleOfSelectedItem ?? "AI"
        modelField.stringValue = ""; keyField.stringValue = ""; headers.string = "{}"
        modelSelection.configure([], selected: [], windows: [:], detected: [:])
        authPicker.selectItem(at: 0); temperature.stringValue = ""; keyField.isHidden = kind == .ollama
        updateEndpoint()
    }
    @objc private func protocolChanged() {
        let kind = AIProtocolKind.allCases[protocolPicker.indexOfSelectedItem]
        if AIProtocolKind.allCases.contains(where: { $0.defaultBaseURL == baseField.stringValue }) { baseField.stringValue = kind.defaultBaseURL }
        if AIProtocolKind.allCases.contains(where: { $0.title == nameField.stringValue }) || nameField.stringValue == "OpenAI" { nameField.stringValue = kind.title }
        updateEndpoint()
    }
    func controlTextDidChange(_ obj: Notification) { updateEndpoint() }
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
                let models = try await client.modelCatalog(provider: provider, credentials: credentials).filter(\.isConversation)
                guard !models.isEmpty else { throw AIError.invalidConfiguration }
                let recent = store.modelLibrary.recent[provider.id.uuidString] ?? []
                let preferred = recent + ["gpt-6.1-terra", "gpt-6-sol", "gpt-5-mini", "claude-sonnet-4-5", "gemini-2.5-flash"]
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
            let catalog = try await client.modelCatalog(provider: provider, credentials: credentials).filter(\.isConversation)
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
    func windowWillClose(_ notification: Notification) { ticket = UUID(); operation?.cancel(); operation = nil; keyField.stringValue = ""; headers.string = "{}" }
    func present() { load(store.configuration.defaultProviderID); showWindow(nil); window?.makeKeyAndOrderFront(nil) }
}
