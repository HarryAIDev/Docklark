import AppKit
import SessionCore

@MainActor
final class AIAssistantController: NSViewController {
    weak var workspace: SessionWindowController?
    let model: AIAssistantModel
    let input = CommandComposerView()
    let providerPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let targetLabel = NSTextField(wrappingLabelWithString: "")
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let contextLabel = NSTextField(wrappingLabelWithString: "")
    private let modePicker = NSPopUpButton()
    private var modelChooser: AIModelChooser?
    private var remoteExecutor: AIRemoteExecutor?
    private var pickerSignature = ""
    private let starters = NSStackView()
    private let basics = NSButton(checkboxWithTitle: toolText("附带基础信息", "Include environment"), target: nil, action: nil)
    private let messages = ToolDocumentStack()
    private let scroll = NSScrollView()
    private var sendButton: ActionButton!
    private var stopButton: ActionButton!
    private var retryButton: ActionButton!
    private var earlierButton: ActionButton!
    private var displayedMessageLimit = 40
    private var rows: [UUID: AIMessageRow] = [:]
    private var renderedID: UUID?
    private var drafts: [UUID: String] = [:]
    private var attachments: [UUID: String] = [:]
    private var settings: AISettingsController?
    private var historyTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var ended = false

    init(workspace: SessionWindowController, store: AIStore? = nil, client: AIClient = AIClient()) {
        self.workspace = workspace; model = AIAssistantModel(store: store ?? AIStore.forCatalog(workspace.store), client: client)
        super.init(nibName: nil, bundle: nil)
        let executor = AIRemoteExecutor(workspace: workspace); remoteExecutor = executor
        model.toolExecutor = { [weak executor, weak workspace] call, target, directory in
            guard let executor, workspace?.session(target.sessionID)?.canOpenSFTP == true else { throw AIError.toolDenied("请先连接 SSH；本地终端当前使用仅生成命令。") }
            return try await executor.execute(call, target: target, directory: directory)
        }
        build(); model.onChanged = { [weak self] in self?.refresh() }; refreshSession()
        NotificationCenter.default.addObserver(self, selector: #selector(configurationChanged), name: AIStore.changed, object: model.store)
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }
    private func build() {
        view = ToolPanelSurface(); view.identifier = .init("Docklark.AI.Panel")
        targetLabel.font = .systemFont(ofSize: 12, weight: .semibold); targetLabel.maximumNumberOfLines = 3
        let title = NSTextField(labelWithString: toolText("AI 助手", "AI assistant")); title.font = .systemFont(ofSize: 13, weight: .semibold)
        let new = ActionButton(toolText("新建", "New")) { [weak self] in self?.model.newConversation() }
        let history = ActionButton(toolText("历史", "History")) { [weak self] in self?.historyMenu() }
        let settings = ActionButton(toolText("设置", "Settings")) { [weak self] in self?.showSettings() }
        let titleRow = NSStackView(views: [title, NSView(), new, history, settings]); titleRow.spacing = 6
        providerPicker.target = self; providerPicker.action = #selector(providerChanged)
        providerPicker.identifier = .init("Docklark.AI.Provider"); providerPicker.setAccessibilityLabel(toolText("AI 模型配置", "AI model configuration"))
        messages.orientation = .vertical; messages.alignment = .leading; messages.spacing = 14
        messages.detachesHiddenViews = true
        earlierButton = ActionButton(toolText("显示较早消息", "Show earlier messages")) { [weak self] in
            guard let self else { return }; displayedMessageLimit += 40; refresh()
        }
        messages.edgeInsets = NSEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        scroll.documentView = messages; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        messages.translatesAutoresizingMaskIntoConstraints = false; messages.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        basics.state = .on
        let range = ActionButton("查询范围…") { [weak self] in self?.chooseDirectory() }
        range.identifier = .init("Docklark.AI.Scope")
        // Keep context actions available without four permanent buttons above the editor.
        let contextMenu = ActionButton("＋") { [weak self] in
            guard let self else { return }
            let menu = NSMenu()
            menu.addItem(ActionMenuItem(toolText("添加选区", "Add selection")) { [weak self] in self?.attachSelection() })
            menu.addItem(ActionMenuItem(toolText("最近输出", "Recent output")) { [weak self] in self?.attachOutput() })
            menu.addItem(ActionMenuItem(toolText("预览上下文", "Preview context")) { [weak self] in self?.previewContext() })
            menu.addItem(ActionMenuItem(toolText("移除附件", "Remove attachment")) { [weak self] in guard let self, let id = model.activeID else { return }; attachments[id] = nil; refresh() })
            let environment = ActionMenuItem(toolText("附带基础信息", "Include environment")) { [weak self] in guard let self else { return }; basics.state = basics.state == .on ? .off : .on }
            environment.state = basics.state; menu.addItem(environment)
            menu.popUp(positioning: nil, at: NSPoint(x: 12, y: 100), in: view)
        }
        contextMenu.setAccessibilityLabel(toolText("添加与预览上下文", "Attach and preview context"))
        contextLabel.font = .systemFont(ofSize: 11); contextLabel.textColor = .secondaryLabelColor
        input.isRichText = false; input.font = .systemFont(ofSize: 13); input.allowsUndo = true
        input.isAutomaticQuoteSubstitutionEnabled = false; input.isAutomaticDashSubstitutionEnabled = false
        input.textContainerInset = NSSize(width: 6, height: 6); input.isHorizontallyResizable = false
        input.autoresizingMask = [.width]; input.textContainer?.widthTracksTextView = true
        input.onSubmit = { [weak self] in self?.send() }
        input.onCancel = { [weak self] in guard let self, self.model.isGenerating else { return false }; self.model.stop(); return true }
        input.setAccessibilityLabel(toolText("向 AI 提问", "Ask AI")); input.identifier = .init("Docklark.AI.Input")
        input.toolTip = "Enter 发送；Shift+Enter 换行。只读查询自动执行，其他操作先确认。"
        let editor = NSScrollView(); editor.documentView = input; editor.hasVerticalScroller = true; editor.borderType = .bezelBorder
        editor.heightAnchor.constraint(equalToConstant: 84).isActive = true
        sendButton = ActionButton(toolText("发送", "Send")) { [weak self] in self?.send() }
        stopButton = ActionButton(toolText("停止", "Stop")) { [weak self] in self?.model.stop() }
        retryButton = ActionButton(toolText("重试", "Retry")) { [weak self] in self?.model.retryLastQuestion() }
        sendButton.identifier = .init("Docklark.AI.Send"); stopButton.identifier = .init("Docklark.AI.Stop")
        let actions = NSStackView(views: [sendButton!, stopButton!, retryButton!]); actions.spacing = 8
        statusLabel.font = .systemFont(ofSize: 11); statusLabel.textColor = .secondaryLabelColor; statusLabel.maximumNumberOfLines = 4
        modePicker.addItems(withTitles: ["只读自动 · 修改确认", "仅生成命令"])
        modePicker.target = self; modePicker.action = #selector(modeChanged)
        modePicker.identifier = .init("Docklark.AI.Mode")
        let permissions = NSStackView(views: [contextMenu, modePicker, range]); permissions.spacing = 6
        starters.orientation = .vertical; starters.alignment = .leading; starters.spacing = 4
        for (title, prompt) in [("查看当前目录", "请列出已确认目录下的文件，并说明目录路径。"), ("检查磁盘", "请查询磁盘容量和可用空间，指出需要关注的挂载点。"), ("查看资源", "请查询当前连接入口主机的 CPU、内存和负载。"), ("解释选中内容", "请解释附件中的终端输出，给出下一步建议。"), ("分析日志", "请分析已确认目录中的日志；先列出日志文件再选择相关文件。") ] {
            let button = ActionButton(title) { [weak self] in
                guard let self else { return }; if title == "解释选中内容" { attachSelection() }
                input.replaceDraft(with: prompt); input.window?.makeFirstResponder(input)
            }; starters.addArrangedSubview(button)
        }
        let root = NSStackView(views: [titleRow, targetLabel, scroll, starters, contextLabel, editor, providerPicker, permissions, actions, statusLabel])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        for child in [titleRow, targetLabel, providerPicker, scroll, starters, permissions, contextLabel, editor, actions, statusLabel] {
            child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        pin(root, to: view, inset: 12)
    }
    @objc private func configurationChanged() { refresh() }
    @objc private func modeChanged() { model.agentMode = modePicker.indexOfSelectedItem == 0 ? .readOnly : .suggest }
    @objc private func providerChanged() {
        guard !model.isGenerating else { return }
        if let choice = providerPicker.selectedItem?.representedObject as? String, let split = choice.firstIndex(of: "|"), let id = UUID(uuidString: String(choice[..<split])) {
            model.selectModel(providerID: id, model: String(choice[choice.index(after: split)...]))
        } else if providerPicker.selectedItem?.title == "搜索／管理模型…" {
            guard let window = view.window, modelChooser == nil else { return }
            let chooser = AIModelChooser(store: model.store, client: AIClient()); modelChooser = chooser
            chooser.choose(provider: model.provider, window: window) { [weak self] choice in
                guard let self, !ended else { return }
                if let (id, name) = choice { model.selectModel(providerID: id, model: name) }
                modelChooser = nil; pickerSignature = ""; refresh()
            }
        } else { showSettings() }
    }
    private func chooseDirectory() {
        guard !model.isGenerating, let target = model.environment?.target else { return }
        let field = NSTextField(string: model.confirmedDirectory ?? "")
        field.placeholderString = "例如 /root、/home/demo 或 /var/log"; field.frame.size = NSSize(width: 480, height: 28)
        let alert = NSAlert(); alert.messageText = "确认 AI 查询目标与目录"
        alert.informativeText = target.endpoint + "\n查询通过此 SSH 登录入口执行，不跟随终端里的二次 SSH 或容器。请输入允许读取文件的绝对目录；这不改变终端目录。"
        alert.accessoryView = field; alert.addButton(withTitle: "使用此范围"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn, target == model.environment?.target {
            do { try model.confirmDirectory(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
            catch { model.setNotice(error.localizedDescription) }
        }
    }
    func refreshSession() { guard !ended, let workspace else { return }; model.follow(.capture(workspace)) }
    private func refresh() {
        guard !ended else { return }
        if renderedID != model.activeID {
            if let renderedID { drafts[renderedID] = input.string }
            renderedID = model.activeID; input.replaceDraft(with: renderedID.flatMap { drafts[$0] } ?? "")
            displayedMessageLimit = 40
            for row in messages.arrangedSubviews { messages.removeArrangedSubview(row); row.removeFromSuperview() }; rows = [:]
        }
        targetLabel.stringValue = (model.environment?.title ?? "") + "\n" + (model.environment?.endpoint ?? toolText("未关联终端", "No terminal"))
        targetLabel.toolTip = toolText("这里显示连接入口；堡垒机、二次 SSH 或容器环境可能不同。", "This is the connection entry; a nested SSH, bastion or container may have a different environment.")
        let signature = (model.provider.map { $0.id.uuidString + $0.model } ?? "") + model.store.configuration.providers.map { $0.id.uuidString + $0.name + model.store.modelIDs(for: $0).joined() }.joined()
        if signature != pickerSignature || providerPicker.numberOfItems == 0 {
            pickerSignature = signature; providerPicker.removeAllItems()
            for provider in model.store.configuration.providers {
                let ids = model.store.modelIDs(for: provider)
                let recent = model.store.modelLibrary.recent[provider.id.uuidString] ?? []
                let favorite = model.store.modelLibrary.favorites[provider.id.uuidString] ?? []
                let selected = model.provider?.id == provider.id ? [model.provider!.model] : []
                var seen = Set<String>()
                for name in (selected + favorite + recent + [provider.model] + Array(ids.prefix(10))).filter({ seen.insert($0).inserted && !$0.isEmpty }) {
                    let info = AIModelDescriptor(id: name)
                    let item = NSMenuItem(title: (favorite.contains(name) ? "★ " : "") + provider.name + " · " + name + (info.toolSupport == nil ? " · 未验证" : ""), action: nil, keyEquivalent: "")
                    item.representedObject = provider.id.uuidString + "|" + name; providerPicker.menu?.addItem(item)
                    if model.provider?.id == provider.id && model.provider?.model == name { providerPicker.select(item) }
                }
            }
            if model.store.configuration.providers.isEmpty { providerPicker.addItem(withTitle: "添加供应商…") }
            else { providerPicker.menu?.addItem(.separator()); providerPicker.addItem(withTitle: "搜索／管理模型…") }
        }
        starters.isHidden = model.active?.messages.isEmpty != true
        modePicker.isEnabled = !model.isGenerating
        providerPicker.isEnabled = !model.isGenerating; sendButton.isEnabled = !model.isGenerating
        stopButton.isEnabled = model.isGenerating; retryButton.isEnabled = !model.isGenerating && model.active?.messages.contains(where: { $0.role == .user }) == true
        let content = model.activeID.flatMap { attachments[$0] } ?? ""
        contextLabel.stringValue = (model.confirmedDirectory.map { "查询目录：" + $0 } ?? "文件查询前请设置查询范围。") + (content.isEmpty ? "" : " · 附件 \(content.utf8.count) 字节")
        statusLabel.stringValue = model.notice
        let wasAtBottom = scroll.documentVisibleRect.maxY >= messages.bounds.height - 40
        if earlierButton.superview == nil { messages.insertArrangedSubview(earlierButton, at: 0) }
        let remaining = max(0, (model.active?.messages.count ?? 0) - displayedMessageLimit)
        earlierButton.isHidden = remaining == 0
        earlierButton.title = toolText("显示较早消息（剩余 \(remaining) 条）", "Show earlier messages (\(remaining) remaining)")
        let displayed = Array((model.active?.messages ?? []).suffix(displayedMessageLimit)).filter { !($0.role == .assistant && $0.status == .complete && $0.text.isEmpty && $0.toolRecord == nil) }
        let ids = Set(displayed.map(\.id))
        for (id, row) in rows where !ids.contains(id) { messages.removeArrangedSubview(row); row.removeFromSuperview(); rows.removeValue(forKey: id) }
        for (index, message) in displayed.enumerated() {
            if let row = rows[message.id] { row.update(message) }
            else {
                let row = AIMessageRow(message: message, stage: { [weak self] text, source in self?.stage(text, source: source) }, save: { [weak self] in self?.saveCommand($0) }, execute: { [weak self] text, source in self?.executeCommand(text, source: source) })
                rows[message.id] = row; messages.insertArrangedSubview(row, at: index + 1)
                row.widthAnchor.constraint(equalTo: messages.widthAnchor, constant: -8).isActive = true
            }
        }
        messages.layoutSubtreeIfNeeded()
        if wasAtBottom { messages.scroll(NSPoint(x: 0, y: max(0, messages.bounds.height - scroll.contentView.bounds.height))) }
    }
    private func send() {
        guard !ended, let id = model.activeID else { return }
        if model.send(input.string, attachment: attachments[id] ?? "", includeEnvironment: basics.state == .on) {
            input.replaceDraft(with: ""); drafts[id] = ""; attachments[id] = nil; refresh()
        }
    }
    private func appendContext(_ text: String, label: String) {
        guard let id = model.activeID, !text.isEmpty else { return }
        let value = AIContextPolicy.redact(text)
        attachments[id] = AIContextPolicy.bounded((attachments[id].map { $0 + "\n\n" } ?? "") + label + "\n" + value)
        refresh()
    }
    func offerSelection(_ text: String, target: AITerminalTarget) {
        refreshSession()
        guard target == model.environment?.target else { model.setNotice(toolText("会话已变化，请重新选择内容。", "The session changed; select the text again.")); return }
        appendContext(text, label: toolText("终端选区", "Terminal selection"))
        if input.string.isEmpty { input.replaceDraft(with: toolText("请解释这段内容，并给出下一步排查建议。", "Explain this text and suggest the next diagnostic steps.")) }
        input.window?.makeFirstResponder(input)
    }
    private func attachSelection() {
        guard let workspace, let session = workspace.selected, let text = session.terminal.getSelection(), let target = AIEnvironmentSnapshot.capture(workspace).target else { return }
        offerSelection(text, target: target)
    }
    private func attachOutput() {
        guard let workspace, let session = workspace.selected else { return }
        refreshSession()
        appendContext(session.terminal.recentOutputText(maximumLines: 200, maximumBytes: AIContextPolicy.maximumAttachmentBytes), label: toolText("最近终端输出（最多 200 行／32 KiB）", "Recent output (up to 200 lines / 32 KiB)"))
    }
    private func previewContext() {
        previewTask?.cancel()
        let question = input.string, attachment = model.activeID.flatMap { attachments[$0] } ?? "", includeEnvironment = basics.state == .on
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                let content = try await model.preview(question: question, attachment: attachment, includeEnvironment: includeEnvironment)
                guard !ended, !Task.isCancelled else { return }
                showContextPreview(content)
            } catch { model.setNotice((error as? AIError)?.localizedDescription ?? AIError.storageUnavailable.localizedDescription) }
        }
    }
    private func showContextPreview(_ content: String) {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 620, height: 340)); text.isEditable = false; text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.string = content
        text.isHorizontallyResizable = false; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView(frame: text.frame); scroll.documentView = text; scroll.hasVerticalScroller = true
        let alert = NSAlert(); alert.messageText = toolText("本轮上下文预览", "Context for this turn")
        alert.informativeText = toolText("以下按当前模型配置、问题和历史生成，认证密钥不在其中。修改问题、模型或会话后请重新预览。", "Prepared from the current model, question and history. Authentication secrets are excluded. Preview again after changing the question, model or session.")
        alert.accessoryView = scroll; alert.addButton(withTitle: toolText("关闭", "Close")); alert.runModal()
    }
    func showSettings() {
        if settings == nil { settings = AISettingsController(store: model.store) }
        settings?.present()
    }
    private func stage(_ text: String, source: AIMessage) {
        guard source.status == .complete, let workspace, let target = AIEnvironmentSnapshot.capture(workspace).target else { return }
        if source.target != target {
            guard confirm(toolText("将历史命令绑定到当前会话", "Bind this historical command to the current session"),
                          (source.target?.endpoint ?? "") + " → " + target.endpoint + "\n\n" + text,
                          accept: toolText("绑定并填入", "Bind and stage")) else { return }
        }
        _ = workspace.commandController.stageAICommand(text, target: target)
    }
    private func executeCommand(_ command: String, source: AIMessage) {
        guard !model.isGenerating else { return }
        if model.confirmedDirectory == nil { chooseDirectory() }
        guard let directory = model.confirmedDirectory, let target = model.environment?.target else { return }
        model.executeCommand(command, target: target, directory: directory)
    }
    func offerResourceSnapshot(_ snapshot: String) {
        refreshSession(); appendContext(snapshot, label: "资源快照（带采集时间）")
        input.replaceDraft(with: "请根据这份资源快照解释主机状态，区分已知数据与推测，并给出建议。")
        input.window?.makeFirstResponder(input)
    }
    private func saveCommand(_ text: String) {
        guard let workspace else { return }
        let command = QuickCommand(name: String(text.split(separator: "\n").first?.prefix(60) ?? "AI"), text: text, mode: .preview)
        if let edited = editCommand(store: workspace.store, existing: command) { _ = workspace.store.upsert(edited) }
    }
    private func historyMenu() {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem(toolText("打开本连接的历史…", "Open history for this connection…")) { [weak self] in self?.openHistory() })
        menu.addItem(ActionMenuItem(toolText("重命名当前对话…", "Rename conversation…")) { [weak self] in self?.rename() })
        menu.addItem(ActionMenuItem(toolText("删除当前对话…", "Delete conversation…")) { [weak self] in self?.deleteConversation() })
        menu.popUp(positioning: nil, at: NSPoint(x: 10, y: view.bounds.height - 35), in: view)
    }
    private func openHistory() {
        guard !model.isGenerating else { return }
        historyTask?.cancel()
        let environment = model.environment
        historyTask = Task { [weak self] in
            guard let self else { return }
            do {
                await model.flush(); let listing = try await model.store.history.list(limit: 500)
                guard !ended, !Task.isCancelled, model.environment == environment else { return }
                let choices = listing.conversations.filter { $0.endpoint == environment?.endpoint && $0.profileID == environment?.profileID }
                guard !choices.isEmpty else { model.setNotice(toolText("本连接暂无可读取的历史记录。", "No readable history for this connection.")); return }
                let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 560, height: 28), pullsDown: false)
                for choice in choices { let item = NSMenuItem(title: choice.updatedAt.formatted(date: .numeric, time: .shortened) + " · " + choice.title, action: nil, keyEquivalent: ""); item.representedObject = choice.id; picker.menu?.addItem(item) }
                let alert = NSAlert(); alert.messageText = toolText("本机聊天历史", "Local conversation history")
                alert.informativeText = (environment?.endpoint ?? "") + "\n" + toolText("无法读取：\(listing.failed)；仅列出最近 500 个记录中的本连接对话。损坏文件保留。", "Unreadable: \(listing.failed). Showing this connection within the latest 500 records; damaged files are preserved.")
                alert.accessoryView = picker; alert.addButton(withTitle: toolText("打开", "Open")); alert.addButton(withTitle: toolText("取消", "Cancel"))
                if alert.runModal() == .alertFirstButtonReturn, let id = picker.selectedItem?.representedObject as? UUID {
                    let selected = try await model.store.history.load(id)
                    guard !ended, !Task.isCancelled, model.environment == environment else { return }
                    _ = model.restore(selected)
                }
            } catch { model.setNotice(AIError.storageUnavailable.localizedDescription) }
        }
    }
    private func rename() {
        guard let conversation = model.active else { return }
        let field = NSTextField(string: conversation.title); field.frame.size = NSSize(width: 420, height: 26)
        let alert = NSAlert(); alert.messageText = toolText("重命名对话", "Rename conversation"); alert.accessoryView = field
        alert.addButton(withTitle: toolText("保存", "Save")); alert.addButton(withTitle: toolText("取消", "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn, model.activeID == conversation.id { model.rename(field.stringValue) }
    }
    private func deleteConversation() {
        guard let conversation = model.active, confirm(toolText("删除本机对话", "Delete local conversation"), conversation.title, accept: toolText("删除", "Delete")), model.activeID == conversation.id else { return }
        Task { [weak self] in do { try await self?.model.deleteActive() } catch { self?.model.setNotice(AIError.storageUnavailable.localizedDescription) } }
    }
    func stop() {
        ended = true; modelChooser?.close(); modelChooser = nil; historyTask?.cancel(); previewTask?.cancel(); settings?.close(); model.stopAll(); model.onChanged = nil
        input.isEditable = false; sendButton.isEnabled = false; stopButton.isEnabled = false; retryButton.isEnabled = false
        providerPicker.isEnabled = false; NotificationCenter.default.removeObserver(self)
    }
}

@MainActor
private final class AIMessageRow: NSView {
    private let root = NSStackView()
    private var message: AIMessage?
    private let stage: (String, AIMessage) -> Void
    private let save: (String) -> Void
    private let execute: (String, AIMessage) -> Void
    init(message: AIMessage, stage: @escaping (String, AIMessage) -> Void, save: @escaping (String) -> Void, execute: @escaping (String, AIMessage) -> Void) {
        self.stage = stage; self.save = save; self.execute = execute; super.init(frame: .zero)
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 6; pin(root, to: self); update(message)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func add(_ view: NSView) { root.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
    func update(_ message: AIMessage) {
        guard self.message != message else { return }; self.message = message
        root.arrangedSubviews.forEach { root.removeArrangedSubview($0); $0.removeFromSuperview() }
        let name = message.role == .user ? "你" : (message.providerName ?? "AI") + (message.model.map { " · " + $0 } ?? "")
        let title = NSTextField(labelWithString: name + (message.status == .complete ? "" : " · " + (message.status == .streaming ? "处理中" : message.status == .interrupted ? "已停止" : message.status == .failed ? "未完成" : "回答不完整")))
        title.font = .systemFont(ofSize: 11, weight: .semibold); title.textColor = .secondaryLabelColor; add(title)
        if let record = message.toolRecord {
            let summary = NSTextField(wrappingLabelWithString: record.name + " · " + record.state + " · " + record.date.formatted(date: .omitted, time: .shortened) + "\n" + (message.target?.endpoint ?? "") + "\n目录：" + record.directory + (record.command.isEmpty ? "" : "\n" + record.command))
            summary.font = .monospacedSystemFont(ofSize: 11, weight: .regular); summary.isSelectable = true; add(summary)
            let output = NSTextField(wrappingLabelWithString: record.output); output.isSelectable = true; output.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            output.isHidden = true
            let toggle = ActionButton("展开／收起原始结果") { output.isHidden.toggle() }; add(toggle); add(output)
            root.detachesHiddenViews = true; return
        }
        for part in AIMessagePart.parse(AIContextPolicy.bounded(message.text.isEmpty ? "…" : message.text, maximumBytes: 65536)) {
            switch part {
            case .text(let text):
                let body = NSTextField(wrappingLabelWithString: ""); body.isSelectable = true; body.attributedStringValue = AIMarkdownRenderer.render(text); add(body)
            case .code(let block):
                let code = NSTextField(wrappingLabelWithString: block.text); code.isSelectable = true; code.font = .monospacedSystemFont(ofSize: 12, weight: .regular); add(code)
                guard message.status == .complete, message.role == .assistant else { continue }
                let copy = ActionButton("复制代码") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(block.text, forType: .string) }
                var buttons: [NSView] = [copy]
                if block.isShell, (try? AICommandPolicy.validate(block.text)) != nil {
                    let insert = ActionButton("填入命令框") { [weak self] in self?.stage(block.text, message) }; insert.identifier = .init("Docklark.AI.StageCommand")
                    let run = ActionButton("执行…") { [weak self] in self?.execute(block.text, message) }; run.identifier = .init("Docklark.AI.ExecuteCommand")
                    buttons += [insert, run]
                }
                let actions = NSStackView(views: buttons); actions.spacing = 4; add(actions)
                if block.isShell { add(ActionButton("存为快捷命令") { [weak self] in self?.save(block.text) }) }
            }
        }
        if !message.context.isEmpty { add(NSTextField(labelWithString: "已包含上下文 · \(message.context.utf8.count) 字节")) }
        add(ActionButton("复制回答") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(message.text, forType: .string) })
    }
}

@MainActor
enum AIMarkdownRenderer {
    static func render(_ text: String) -> NSAttributedString {
        let output = NSMutableAttributedString(); var fence: String?
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let current = fence {
                if trimmed.hasPrefix(current), trimmed.allSatisfy({ $0 == current.first! }) { fence = nil; continue }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(while: { $0 == trimmed.first! })); continue
            }
            var attributed = fence != nil ? AttributedString(line) : (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
            for range in attributed.runs.map(\.range) { attributed[range].link = nil }
            let rendered = NSMutableAttributedString(attributedString: NSAttributedString(attributed))
            rendered.addAttributes([.font: fence != nil ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) : NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor], range: NSRange(location: 0, length: rendered.length))
            output.append(rendered); output.append(NSAttributedString(string: "\n"))
        }
        return output
    }
}

@MainActor
final class AIAssistantWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 720), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = toolText("AI 助手", "AI assistant"); window.minSize = NSSize(width: 360, height: 480); window.isReleasedWhenClosed = false
        super.init(window: window); window.delegate = self; window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init()") }
    func windowWillClose(_ notification: Notification) { onClose?() }
}
