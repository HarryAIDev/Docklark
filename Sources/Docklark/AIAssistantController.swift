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
        let selection = ActionButton(toolText("添加选区", "Selection")) { [weak self] in self?.attachSelection() }
        let recent = ActionButton(toolText("最近输出", "Output")) { [weak self] in self?.attachOutput() }
        let preview = ActionButton(toolText("预览", "Preview")) { [weak self] in self?.previewContext() }
        let clear = ActionButton(toolText("移除", "Remove")) { [weak self] in
            guard let self, let id = model.activeID else { return }; attachments[id] = nil; refresh()
        }
        let contextRow = NSStackView(views: [selection, recent, preview, clear]); contextRow.spacing = 6
        contextLabel.font = .systemFont(ofSize: 11); contextLabel.textColor = .secondaryLabelColor
        input.isRichText = false; input.font = .systemFont(ofSize: 13); input.allowsUndo = true
        input.isAutomaticQuoteSubstitutionEnabled = false; input.isAutomaticDashSubstitutionEnabled = false
        input.textContainerInset = NSSize(width: 6, height: 6); input.isHorizontallyResizable = false
        input.autoresizingMask = [.width]; input.textContainer?.widthTracksTextView = true
        input.onSubmit = { [weak self] in self?.send() }
        input.onCancel = { [weak self] in guard let self, self.model.isGenerating else { return false }; self.model.stop(); return true }
        input.setAccessibilityLabel(toolText("向 AI 提问", "Ask AI")); input.identifier = .init("Docklark.AI.Input")
        input.toolTip = toolText("Enter 发送；Shift+Enter 换行。AI 命令需填入底部命令框后手动发送。", "Enter sends; Shift+Enter inserts a newline. Generated commands must be staged and sent manually.")
        let editor = NSScrollView(); editor.documentView = input; editor.hasVerticalScroller = true; editor.borderType = .bezelBorder
        editor.heightAnchor.constraint(equalToConstant: 84).isActive = true
        sendButton = ActionButton(toolText("发送", "Send")) { [weak self] in self?.send() }
        stopButton = ActionButton(toolText("停止", "Stop")) { [weak self] in self?.model.stop() }
        retryButton = ActionButton(toolText("重试", "Retry")) { [weak self] in self?.model.retryLastQuestion() }
        sendButton.identifier = .init("Docklark.AI.Send"); stopButton.identifier = .init("Docklark.AI.Stop")
        let actions = NSStackView(views: [sendButton!, stopButton!, retryButton!]); actions.spacing = 8
        statusLabel.font = .systemFont(ofSize: 11); statusLabel.textColor = .secondaryLabelColor; statusLabel.maximumNumberOfLines = 4
        let root = NSStackView(views: [titleRow, targetLabel, providerPicker, scroll, basics, contextRow, contextLabel, editor, actions, statusLabel])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        for child in [titleRow, targetLabel, providerPicker, scroll, contextRow, contextLabel, editor, actions, statusLabel] {
            child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        pin(root, to: view, inset: 12)
    }
    @objc private func configurationChanged() { refresh() }
    @objc private func providerChanged() {
        if let id = providerPicker.selectedItem?.representedObject as? UUID { model.selectProvider(id) }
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
        let previousID = model.provider?.id
        providerPicker.removeAllItems()
        for provider in model.store.configuration.providers {
            let item = NSMenuItem(title: provider.name + " · " + provider.model, action: nil, keyEquivalent: "")
            item.representedObject = provider.id; providerPicker.menu?.addItem(item)
        }
        if let item = providerPicker.itemArray.first(where: { $0.representedObject as? UUID == previousID }) { providerPicker.select(item) }
        else { providerPicker.addItem(withTitle: toolText("请在设置中添加模型", "Add a model in Settings")); providerPicker.selectItem(at: providerPicker.numberOfItems - 1) }
        providerPicker.isEnabled = !model.isGenerating; sendButton.isEnabled = !model.isGenerating
        stopButton.isEnabled = model.isGenerating; retryButton.isEnabled = !model.isGenerating && model.active?.messages.contains(where: { $0.role == .user }) == true
        let content = model.activeID.flatMap { attachments[$0] } ?? ""
        contextLabel.stringValue = content.isEmpty ? toolText("终端输出不会自动发送。", "Terminal output is not sent automatically.") : toolText("已附加 \(content.utf8.count) 字节 · 可预览／移除", "Attached \(content.utf8.count) bytes · preview or remove")
        statusLabel.stringValue = model.notice
        let wasAtBottom = scroll.documentVisibleRect.maxY >= messages.bounds.height - 40
        if earlierButton.superview == nil { messages.insertArrangedSubview(earlierButton, at: 0) }
        let remaining = max(0, (model.active?.messages.count ?? 0) - displayedMessageLimit)
        earlierButton.isHidden = remaining == 0
        earlierButton.title = toolText("显示较早消息（剩余 \(remaining) 条）", "Show earlier messages (\(remaining) remaining)")
        let displayed = Array((model.active?.messages ?? []).suffix(displayedMessageLimit))
        let ids = Set(displayed.map(\.id))
        for (id, row) in rows where !ids.contains(id) { messages.removeArrangedSubview(row); row.removeFromSuperview(); rows.removeValue(forKey: id) }
        for (index, message) in displayed.enumerated() {
            if let row = rows[message.id] { row.update(message) }
            else {
                let row = AIMessageRow(message: message, stage: { [weak self] text, source in self?.stage(text, source: source) }, save: { [weak self] in self?.saveCommand($0) })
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
        ended = true; historyTask?.cancel(); previewTask?.cancel(); settings?.close(); model.stopAll(); model.onChanged = nil
        input.isEditable = false; sendButton.isEnabled = false; stopButton.isEnabled = false; retryButton.isEnabled = false
        providerPicker.isEnabled = false; NotificationCenter.default.removeObserver(self)
    }
}

@MainActor
private final class AIMessageRow: NSView {
    private let header = NSTextField(labelWithString: "")
    private let body = NSTextField(wrappingLabelWithString: "")
    private let actions = NSStackView()
    private var message: AIMessage?
    private let stage: (String, AIMessage) -> Void
    private let save: (String) -> Void
    init(message: AIMessage, stage: @escaping (String, AIMessage) -> Void, save: @escaping (String) -> Void) {
        self.stage = stage; self.save = save
        super.init(frame: .zero)
        header.font = .systemFont(ofSize: 11, weight: .semibold); header.textColor = .secondaryLabelColor
        body.isSelectable = true; body.font = .systemFont(ofSize: 13); body.maximumNumberOfLines = 0
        actions.orientation = .vertical; actions.alignment = .leading; actions.spacing = 6
        let root = NSStackView(views: [header, body, actions]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 6
        for view in [header, body, actions] { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self); update(message)
    }
    required init?(coder: NSCoder) { fatalError("Use init(message:stage:save:)") }
    func update(_ message: AIMessage) {
        guard self.message != message else { return }; self.message = message
        let state: String
        switch message.status {
        case .complete: state = ""
        case .streaming: state = toolText(" · 生成中", " · Generating")
        case .interrupted: state = toolText(" · 已停止", " · Stopped")
        case .failed: state = toolText(" · 未完成", " · Failed")
        case .truncated: state = toolText(" · 回答不完整", " · Incomplete")
        }
        header.stringValue = (message.role == .user ? toolText("你", "You") : (message.providerName ?? "AI") + " · " + (message.model ?? "")) + state
        if let usage = message.usage { header.toolTip = "Token: \(usage.inputTokens.map(String.init) ?? "—") / \(usage.outputTokens.map(String.init) ?? "—")" }
        body.attributedStringValue = AIMarkdownRenderer.render(AIContextPolicy.bounded(message.text.isEmpty ? "…" : message.text, maximumBytes: 65536))
        for child in actions.arrangedSubviews { actions.removeArrangedSubview(child); child.removeFromSuperview() }
        if !message.context.isEmpty {
            let attached = NSTextField(labelWithString: toolText("已包含上下文 · \(message.context.utf8.count) 字节", "Context included · \(message.context.utf8.count) bytes"))
            attached.font = .systemFont(ofSize: 10); attached.textColor = .secondaryLabelColor; actions.addArrangedSubview(attached)
        }
        let copyAll = ActionButton(toolText("复制回答", "Copy message")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(message.text, forType: .string) }
        actions.addArrangedSubview(copyAll)
        for (index, block) in AICommandPolicy.blocks(in: message).prefix(32).enumerated() {
            let copy = ActionButton(toolText("复制代码 \(index + 1)", "Copy code \(index + 1)")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(block.text, forType: .string) }
            var buttons: [NSView] = [copy]
            if block.isShell, (try? AICommandPolicy.validate(block.text)) != nil {
                let insert = ActionButton(toolText("填入命令框", "Stage command")) { [weak self] in self?.stage(block.text, message) }
                insert.identifier = .init("Docklark.AI.StageCommand")
                let save = ActionButton(toolText("存为快捷命令", "Save command")) { [weak self] in self?.save(block.text) }
                buttons += [insert, save]
            }
            let row = NSStackView(views: buttons); row.spacing = 5; actions.addArrangedSubview(row)
        }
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
