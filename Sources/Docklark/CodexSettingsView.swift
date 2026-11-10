import AppKit
import SessionCore

@MainActor
final class CodexSettingsView: NSView {
    private let store: AIStore
    private let auth = NSPopUpButton()
    private let providers = NSPopUpButton()
    private let executable = NSTextField()
    private let models = NSComboBox()
    private let status = NSTextField(wrappingLabelWithString: "尚未检测运行时")
    private let defaultAgent = NSButton(checkboxWithTitle: "新对话默认使用 Codex", target: nil, action: nil)
    private var task: Task<Void, Never>?
    private var loginLease: CodexAccountSession.Lease?
    override var isFlipped: Bool { true }
    init(store: AIStore) {
        self.store = store; super.init(frame: .zero)
        auth.addItems(withTitles: ["使用已保存的供应商 Key", "使用 ChatGPT 账户"]); auth.target = self; auth.action = #selector(changed)
        auth.identifier = .init("Docklark.Codex.Authentication"); providers.identifier = .init("Docklark.Codex.Provider")
        executable.placeholderString = "自动检测，也可选择 Codex 可执行文件"; executable.identifier = .init("Docklark.Codex.Executable")
        models.placeholderString = "检测后选择模型，也可填写模型 ID"; models.identifier = .init("Docklark.Codex.Model")
        let detect = ActionButton("检测 Codex") { [weak self] in self?.detect() }; detect.identifier = .init("Docklark.Codex.Check")
        let browse = ActionButton("选择…") { [weak self] in
            guard let self, let window else { return }
            let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.canChooseFiles = true; panel.treatsFilePackagesAsDirectories = true
            panel.beginSheetModal(for: window) { [weak self] response in if response == .OK, let path = panel.url?.path { self?.executable.stringValue = path } }
        }
        let login = ActionButton("登录 ChatGPT…") { [weak self] in self?.login() }; login.identifier = .init("Docklark.Codex.Login")
        let account = ActionButton("检查登录") { [weak self] in self?.checkAccount() }
        let test = ActionButton("测试 Codex 对话") { [weak self] in self?.test() }; test.identifier = .init("Docklark.Codex.Test")
        let save = ActionButton("保存 Agent 设置") { [weak self] in self?.save() }; save.identifier = .init("Docklark.Codex.Save")
        let title = NSTextField(labelWithString: "Codex"); title.font = .systemFont(ofSize: 22, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: "使用 Codex 分析问题、规划步骤并调用当前 SSH 会话。聊天中可随时切换内置助手与 Codex。")
        detail.textColor = .secondaryLabelColor; detail.font = .systemFont(ofSize: 12)
        let heading = NSStackView(views: [AIProviderBrandView("codex", size: 44), NSStackView(views: [title, detail])]); heading.spacing = 14
        (heading.arrangedSubviews.last as? NSStackView)?.orientation = .vertical; (heading.arrangedSubviews.last as? NSStackView)?.alignment = .leading
        func label(_ text: String) -> NSTextField { let field = NSTextField(labelWithString: text); field.font = .systemFont(ofSize: 11); field.textColor = .secondaryLabelColor; return field }
        status.font = .systemFont(ofSize: 12); status.isSelectable = true; status.identifier = .init("Docklark.Codex.Status")
        let note = NSTextField(wrappingLabelWithString: "供应商 Key 从本地加密库读取。ChatGPT 登录仅保留在当前运行时内存，锁定或重启运行时后需重新登录；同一账户的请求依次处理。SSH 修改仍需 Docklark 确认。")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        let root = NSStackView(views: [heading,
            aiSettingsCard("运行时", views: [label("Codex 可执行文件"), NSStackView(views: [executable, browse, detect]), status]),
            aiSettingsCard("账户与模型", views: [label("连接方式"), auth, label("Responses 供应商"), providers, NSStackView(views: [login, account, NSView()]), label("默认模型"), models, defaultAgent, note]),
            NSStackView(views: [test, NSView(), save])])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 16
        for view in root.arrangedSubviews { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func refresh() {
        let settings = CodexConfiguration.shared.value
        executable.stringValue = settings.executable; models.stringValue = settings.model
        auth.selectItem(at: settings.authMode == "chatgpt" ? 1 : 0); defaultAgent.state = settings.defaultAgent ? .on : .off
        providers.removeAllItems()
        for provider in store.configuration.providers where provider.kind == .openAIResponses {
            let item = NSMenuItem(title: provider.name, action: nil, keyEquivalent: ""); item.representedObject = provider.id
            item.image = AIProviderBrandView.icon(AIProviderPreset.inferred(provider).id); providers.menu?.addItem(item)
            if provider.id == settings.providerID || settings.providerID == nil && provider.id == store.configuration.defaultProviderID { providers.select(item) }
        }
        if providers.numberOfItems == 0 { providers.addItem(withTitle: "先在供应商页添加 Responses 连接") }
        changed()
        if let path = CodexConfiguration.executable(settings.executable) { status.stringValue = "已找到 Codex · " + path.path }
    }
    @objc private func changed() { providers.isEnabled = auth.indexOfSelectedItem == 0 }
    private func settings() -> CodexPreferences {
        var value = CodexConfiguration.shared.value; value.executable = executable.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        value.authMode = auth.indexOfSelectedItem == 1 ? "chatgpt" : "provider"; value.providerID = providers.selectedItem?.representedObject as? UUID
        value.model = models.stringValue.trimmingCharacters(in: .whitespacesAndNewlines); value.defaultAgent = defaultAgent.state == .on; return value
    }
    private func save() { let value = settings(); guard !value.model.isEmpty else { status.stringValue = "请选择默认模型。"; return }; CodexConfiguration.shared.save(value); status.stringValue = "已保存；可在聊天顶部切换到 Codex。" }
    private func perform(_ action: @escaping @MainActor () async throws -> String) {
        task?.cancel(); status.stringValue = "正在连接 Codex…"
        task = Task { [weak self] in
            do { let text = try await action(); guard !Task.isCancelled else { return }; self?.status.stringValue = text }
            catch { guard !Task.isCancelled else { return }; self?.status.stringValue = error.localizedDescription }
        }
    }
    private func detect() {
        let snapshot = settings()
        perform { [weak self] in
            let lease = snapshot.authMode == "chatgpt" ? try await CodexAccountSession.shared.acquire(settings: snapshot) : nil
            let rpc = lease?.client ?? CodexRPCClient()
            defer { if let lease { CodexAccountSession.shared.release(lease) } else { rpc.close() } }
            if lease == nil { try await rpc.start(settings: snapshot) }
            let result = try await rpc.request("model/list", ["includeHidden": false])
            let ids = (result["data"] as? [[String: Any]] ?? []).compactMap { $0["model"] as? String }
            CodexConfiguration.shared.models = ids; NotificationCenter.default.post(name: CodexConfiguration.changed, object: nil)
            self?.models.removeAllItems(); self?.models.addItems(withObjectValues: ids)
            return "Codex \(rpc.version) · 已读取 \(ids.count) 个模型目录；模型权限以实际对话为准。"
        }
    }
    private func login() {
        var snapshot = settings(); snapshot.authMode = "chatgpt"
        perform { [weak self] in
            guard let self else { throw CancellationError() }
            if loginLease != nil { CodexAccountSession.shared.close(); loginLease = nil }
            let lease = try await CodexAccountSession.shared.acquire(settings: snapshot)
            loginLease = lease; let rpc = lease.client
            rpc.onNotification = { [weak self] method, params in
                guard method == "account/login/completed" else { return }
                self?.status.stringValue = params["success"] as? Bool == true ? "ChatGPT 登录成功，仅在当前运行时内存中保留。" : "登录未完成，可重新登录。"
                CodexAccountSession.shared.release(lease); self?.loginLease = nil
            }
            do {
                let result = try await rpc.request("account/login/start", ["type": "chatgpt"])
                guard let text = result["authUrl"] as? String, let url = URL(string: text), url.scheme == "https", let host = url.host,
                      host == "chatgpt.com" || host == "openai.com" || host.hasSuffix(".openai.com") else { throw CodexRuntimeError.message("Codex 未返回有效的官方登录地址。") }
                NSWorkspace.shared.open(url); return "已打开登录页面，完成后会自动更新状态。"
            } catch {
                if loginLease?.id == lease.id { CodexAccountSession.shared.close(); loginLease = nil }
                throw error
            }
        }
    }
    private func checkAccount() {
        var snapshot = settings(); snapshot.authMode = "chatgpt"
        perform {
            let lease = try await CodexAccountSession.shared.acquire(settings: snapshot)
            defer { CodexAccountSession.shared.release(lease) }
            let rpc = lease.client
            let result = try await rpc.request("account/read", ["refreshToken": false])
            return result["account"] is [String: Any] ? "ChatGPT 已登录。" : "尚未登录 ChatGPT。"
        }
    }
    private func test() {
        let snapshot = settings()
        perform { [store] in
            var provider = store.configuration.providers.first { $0.id == snapshot.providerID } ?? store.configuration.providers.first { $0.kind == .openAIResponses }
            if snapshot.authMode == "chatgpt" { provider = AIProviderConfiguration(name: "ChatGPT") }
            guard var provider else { throw CodexRuntimeError.message("请先添加 Responses 供应商。") }; provider.model = snapshot.model
            let credentials = snapshot.authMode == "chatgpt" ? AICredentials() : try await store.credentials(for: provider)
            let runner = CodexAgentRun(); var answer = ""
            try await runner.run(settings: snapshot, provider: provider, credentials: credentials, instructions: "Reply briefly in Simplified Chinese. Do not use tools.", input: "请只回复：Codex 连接正常。", tools: [], onMessage: { _, text, replace, _ in if replace { answer = text } else { answer += text } }, execute: { _ in throw AIError.invalidCommand })
            return "已完成真实 Codex 对话：" + String(answer.prefix(160))
        }
    }
    func cancelPending() { task?.cancel(); if loginLease != nil { CodexAccountSession.shared.close(); loginLease = nil } }
}
