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
    private let statusRow = NSStackView()
    private let capacityView = AIContextUsageView()
    private let fileTray = AIAttachmentTray()
    private var files: [UUID: [AIAttachment]] = [:]
    private var attachmentTasks: [UUID: Task<Void, Never>] = [:]
    private let modePicker = NSPopUpButton()
    private let runtimePicker = NSPopUpButton()
    private var modelChooser: AIModelChooser?
    private var remoteExecutor: AIRemoteExecutor?
    private var pickerSignature = ""
    private let starters = NSStackView()
    private let basics = NSButton(checkboxWithTitle: toolText("附带基础信息", "Include environment"), target: nil, action: nil)
    private let messages = ToolDocumentStack()
    private let scroll = AIConversationScrollView()
    private var latestButton: ActionButton!
    private lazy var displayUpdates = AIFrameCoalescer { [weak self] in self?.refresh() }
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
    private let historyBrowser = AIHistoryBrowserView()
    private var historyVisible = false
    private var historySurfaces: [NSView] = []
    private var historyButton: NSButton?
    private var previewTask: Task<Void, Never>?
    private var ended = false

    init(workspace: SessionWindowController, store: AIStore? = nil, client: AIClient = AIClient()) {
        self.workspace = workspace; model = AIAssistantModel(store: store ?? AIStore.forCatalog(workspace.store), client: client)
        super.init(nibName: nil, bundle: nil)
        let executor = AIRemoteExecutor(workspace: workspace); remoteExecutor = executor
        model.onTaskStarting = { [weak executor] target in executor?.beginTask(target) }
        model.directoryResolver = { [weak executor] target in
            guard let executor else { throw CancellationError() }; return try await executor.resolveDirectory(target)
        }
        model.toolExecutor = { [weak executor, weak workspace] execution, target in
            guard let executor, workspace?.session(target.sessionID)?.canOpenSFTP == true else { throw AIError.toolDenied("请先连接 SSH；本地终端当前使用仅生成命令。") }
            return try await executor.execute(execution, target: target)
        }
        build(); model.onChanged = { [weak self] in guard let self else { return }; displayUpdates.request(immediate: !model.isGenerating) }; refreshSession()
        NotificationCenter.default.addObserver(self, selector: #selector(configurationChanged), name: AIStore.changed, object: model.store)
        NotificationCenter.default.addObserver(self, selector: #selector(configurationChanged), name: CodexConfiguration.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(vaultWillLock), name: LocalVaultController.willLock, object: nil)
    }
    @objc private func vaultWillLock() {
        model.stopAll(); historyTask?.cancel(); previewTask?.cancel()
        closeHistory()
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }
    private func build() {
        view = ToolPanelSurface(); view.identifier = .init("Docklark.AI.Panel")
        targetLabel.font = .systemFont(ofSize: 11, weight: .medium); targetLabel.maximumNumberOfLines = 2
        let title = NSTextField(labelWithString: toolText("终端 AI", "Terminal AI")); title.font = .systemFont(ofSize: 13, weight: .semibold)
        let symbol = NSImageView(image: NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)!)
        symbol.contentTintColor = .controlAccentColor
        func icon(_ title: String, _ symbol: String, _ id: String, _ action: @escaping () -> Void) -> NSButton {
            let button = ActionButton(title, action: action)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil); button.imagePosition = .imageOnly
            button.isBordered = false; button.toolTip = title; button.setAccessibilityLabel(title); button.identifier = .init(id)
            button.widthAnchor.constraint(equalToConstant: 25).isActive = true
            return button
        }
        let new = icon("新建对话", "plus", "Docklark.AI.New") { [weak self] in self?.closeHistory(); self?.model.newConversation() }
        let history = icon("对话历史", "clock.arrow.circlepath", "Docklark.AI.History") { [weak self] in self?.toggleHistory() }; historyButton = history
        let settings = icon("AI 设置", "gearshape", "Docklark.AI.Settings") { [weak self] in self?.showSettings() }
        runtimePicker.addItems(withTitles: ["内置助手", "Codex"]); runtimePicker.controlSize = .small; runtimePicker.isBordered = false
        runtimePicker.identifier = .init("Docklark.AI.Agent"); runtimePicker.setAccessibilityLabel("AI Agent")
        runtimePicker.item(at: 1)?.image = AIProviderBrandView.icon("codex")
        runtimePicker.target = self; runtimePicker.action = #selector(runtimeChanged)
        let titleRow = NSStackView(views: [symbol, title, runtimePicker, NSView(), new, history, settings]); titleRow.spacing = 5
        let range = icon("工作目录：跟随终端或固定目录", "folder", "Docklark.AI.Scope") { [weak self] in self?.chooseDirectory() }
        contextLabel.font = .systemFont(ofSize: 10); contextLabel.textColor = .secondaryLabelColor; contextLabel.lineBreakMode = .byTruncatingMiddle
        contextLabel.maximumNumberOfLines = 1
        let directoryRow = NSStackView(views: [range, contextLabel]); directoryRow.spacing = 4
        contextLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        (providerPicker.cell as? NSPopUpButtonCell)?.usesItemFromMenu = false
        providerPicker.target = self; providerPicker.action = #selector(providerChanged)
        providerPicker.identifier = .init("Docklark.AI.Provider"); providerPicker.setAccessibilityLabel("AI 供应商与模型")
        providerPicker.controlSize = .small; providerPicker.isBordered = false; providerPicker.font = .systemFont(ofSize: 11)
        providerPicker.cell?.lineBreakMode = .byTruncatingMiddle
        providerPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        providerPicker.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        messages.orientation = .vertical; messages.alignment = .leading; messages.spacing = 15
        messages.detachesHiddenViews = true
        earlierButton = ActionButton("显示较早消息") { [weak self] in guard let self else { return }; displayedMessageLimit += 40; refresh() }
        messages.edgeInsets = NSEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        scroll.documentView = messages; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        messages.translatesAutoresizingMaskIntoConstraints = false; messages.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        let conversation = NSView(); pin(scroll, to: conversation)
        latestButton = ActionButton("回到最新") { [weak self] in self?.scroll.returnToLatest() }
        latestButton.identifier = .init("Docklark.AI.Latest"); latestButton.controlSize = .small
        latestButton.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
        latestButton.setAccessibilityLabel("回到最新消息"); latestButton.toolTip = "回到最新消息"
        latestButton.translatesAutoresizingMaskIntoConstraints = false; conversation.addSubview(latestButton)
        NSLayoutConstraint.activate([latestButton.trailingAnchor.constraint(equalTo: conversation.trailingAnchor, constant: -20), latestButton.bottomAnchor.constraint(equalTo: conversation.bottomAnchor, constant: -8)])
        scroll.onFollowingChanged = { [weak self] in
            guard let self else { return }
            let hidden = scroll.followsLatest || scroll.distanceFromLatest < 2
            if latestButton.isHidden != hidden { latestButton.isHidden = hidden }
        }
        latestButton.isHidden = true
        basics.state = .on
        let contextMenu = icon("添加与预览上下文", "plus.circle", "Docklark.AI.Attach") { [weak self] in
            guard let self else { return }
            let menu = NSMenu()
            menu.addItem(ActionMenuItem("添加文件…") { [weak self] in self?.chooseFiles(imagesOnly: false) })
            menu.addItem(ActionMenuItem("添加图片…") { [weak self] in self?.chooseFiles(imagesOnly: true) })
            menu.addItem(ActionMenuItem("添加文本片段…") { [weak self] in self?.attachNote() })
            menu.addItem(ActionMenuItem("引用主机…") { [weak self] in self?.attachHost() })
            let prompt = NSMenuItem(title: "常用提示", action: nil, keyEquivalent: ""); let prompts = NSMenu()
            for text in ["解释所附内容，给出排查建议。", "只读检查系统资源并汇总。", "分析附件中的日志，区分事实与推测。"] { prompts.addItem(ActionMenuItem(text) { [weak self] in self?.input.replaceDraft(with: text); self?.refresh() }) }
            prompt.submenu = prompts; menu.addItem(prompt); menu.addItem(.separator())
            menu.addItem(ActionMenuItem("添加终端选区") { [weak self] in self?.attachSelection() })
            menu.addItem(ActionMenuItem("添加最近输出") { [weak self] in self?.attachOutput() })
            menu.addItem(ActionMenuItem("预览本次上下文") { [weak self] in self?.previewContext() })
            menu.addItem(ActionMenuItem("移除附件") { [weak self] in guard let self, let id = model.activeID else { return }; attachments[id] = nil; files[id] = nil; refresh() })
            let environment = ActionMenuItem("附带主机基础信息") { [weak self] in guard let self else { return }; basics.state = basics.state == .on ? .off : .on }
            environment.state = basics.state; menu.addItem(environment)
            menu.popUp(positioning: nil, at: NSPoint(x: 12, y: 110), in: view)
        }
        fileTray.onRemove = { [weak self] id in guard let self, let active = model.activeID else { return }; files[active]?.removeAll { $0.id == id }; refresh() }
        input.registerForDraggedTypes([.fileURL, .png, .tiff])
        input.onAttachmentPaste = { [weak self] board in self?.acceptPasteboard(board) ?? false }
        input.onDraftEdited = { [weak self] in self?.displayUpdates.request() }
        input.isRichText = false; input.font = .systemFont(ofSize: 13); input.allowsUndo = true
        input.placeholder = "告诉我你想了解或完成的事情…\nEnter 发送，Shift+Enter 换行"
        input.isAutomaticQuoteSubstitutionEnabled = false; input.isAutomaticDashSubstitutionEnabled = false
        input.textContainerInset = NSSize(width: 3, height: 6); input.isHorizontallyResizable = false
        input.autoresizingMask = [.width]; input.textContainer?.widthTracksTextView = true; input.drawsBackground = false
        input.homeAndEndMoveToLineBoundaries = true
        input.onSubmit = { [weak self] in self?.send() }
        input.onCancel = { [weak self] in guard let self, self.model.isGenerating else { return false }; self.model.stop(); return true }
        input.setAccessibilityLabel("向 AI 提问"); input.identifier = .init("Docklark.AI.Input")
        let editor = AIOverlayScrollView(); editor.documentView = input; editor.hasVerticalScroller = true; editor.drawsBackground = false
        editor.heightAnchor.constraint(equalToConstant: 76).isActive = true
        sendButton = AIComposerActionButton("发送") { [weak self] in self?.send() }
        sendButton.identifier = .init("Docklark.AI.Send"); sendButton.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "发送")
        sendButton.imagePosition = .imageOnly; sendButton.isBordered = false; sendButton.contentTintColor = .controlAccentColor; sendButton.setAccessibilityLabel("发送")
        stopButton = AIComposerActionButton("停止") { [weak self] in self?.model.stop() }
        stopButton.identifier = .init("Docklark.AI.Stop"); stopButton.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "停止")
        stopButton.imagePosition = .imageOnly; stopButton.isBordered = false; stopButton.setAccessibilityLabel("停止")
        for button in [sendButton!, stopButton!] {
            button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
            button.image = button.image?.withSymbolConfiguration(button.symbolConfiguration!)
            button.imageScaling = .scaleProportionallyDown; button.controlSize = .regular
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.toolTip = button.title
        }
        configureModePicker()
        let footer = NSStackView(views: [contextMenu, providerPicker, modePicker, NSView(), capacityView, sendButton!, stopButton!]); footer.spacing = 3; footer.detachesHiddenViews = true
        let composer = NSStackView(views: [fileTray, editor, footer]); composer.orientation = .vertical; composer.alignment = .leading; composer.spacing = 3; composer.distribution = .fill; composer.detachesHiddenViews = true
        for child in composer.arrangedSubviews { child.widthAnchor.constraint(equalTo: composer.widthAnchor).isActive = true }
        let composerBox = AIMessageRow.surface(composer)
        retryButton = ActionButton("重试上次") { [weak self] in self?.model.retryLastQuestion() }; retryButton.controlSize = .small
        statusLabel.font = .systemFont(ofSize: 11); statusLabel.textColor = .secondaryLabelColor; statusLabel.maximumNumberOfLines = 4; statusLabel.isSelectable = true
        statusRow.addArrangedSubview(statusLabel); statusRow.addArrangedSubview(retryButton!); statusRow.spacing = 4
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        starters.orientation = .vertical; starters.alignment = .leading; starters.spacing = 7
        let welcome = NSTextField(wrappingLabelWithString: "从当前终端开始\n我会查询真实状态，再整理成清楚的结果。")
        welcome.font = .systemFont(ofSize: 12); welcome.textColor = .secondaryLabelColor; starters.addArrangedSubview(welcome)
        let prompts = [("查看当前目录", "看看当前目录有哪些文件，按类型汇总。"), ("检查磁盘", "检查这台机器的磁盘空间，指出需要关注的挂载点。"), ("运行服务", "这台机器正在运行哪些服务？请自动查询并汇总。"), ("监听端口", "查看监听端口，按端口、进程和监听范围整理成表格。"), ("查看资源", "检查 CPU、内存和负载，说明是否存在资源压力。"), ("分析日志", "请根据我提供的日志分析问题，并给出下一步排查建议。")]
        for offset in stride(from: 0, to: prompts.count, by: 2) {
            let row = NSStackView(); row.spacing = 6; row.distribution = .fillEqually
            for (title, prompt) in prompts[offset..<min(offset + 2, prompts.count)] {
                let button = ActionButton(title) { [weak self] in self?.input.replaceDraft(with: prompt); self?.send() }; button.controlSize = .small; row.addArrangedSubview(button)
            }
            starters.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: starters.widthAnchor).isActive = true
        }
        historySurfaces = [targetLabel, directoryRow, starters, conversation, composerBox, statusRow]
        historyBrowser.isHidden = true
        historyBrowser.onClose = { [weak self] in self?.closeHistory() }
        historyBrowser.loader = { [weak self] offset in
            guard let self, !ended else { throw CancellationError() }
            await model.flush(); return try await model.store.history.browse(offset: offset)
        }
        historyBrowser.onOpen = { [weak self] in self?.openHistory($0) }
        historyBrowser.onRename = { [weak self] id, title in
            guard let self, !ended else { throw CancellationError() }; try await model.renameHistory(id, title: title)
        }
        historyBrowser.onDelete = { [weak self] id in
            guard let self, !ended else { throw CancellationError() }; try await model.deleteHistory(id)
        }
        let root = NSStackView(views: [titleRow, targetLabel, directoryRow, historyBrowser, starters, conversation, composerBox, statusRow])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 9; root.detachesHiddenViews = true; root.distribution = .fill
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: view, inset: 12)
    }
    @objc private func configurationChanged() { refresh() }
    private func configureModePicker() {
        modePicker.identifier = .init("Docklark.AI.Mode"); modePicker.setAccessibilityLabel("AI 执行权限")
        modePicker.target = self; modePicker.action = #selector(modeChanged)
        modePicker.controlSize = .small; modePicker.font = .systemFont(ofSize: 11); modePicker.isBordered = false
        (modePicker.cell as? NSPopUpButtonCell)?.usesItemFromMenu = false
        func option(_ mode: AIAgentMode, _ title: String, _ detail: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.subtitle = detail
            if mode == .trusted { item.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.systemOrange]) }
            modePicker.menu?.addItem(item)
        }
        option(.confirm, "逐条批准", "每条命令执行前都需要你批准")
        option(.readOnly, "替我判断", "已识别的只读查询自动执行，其他命令请你批准")
        option(.trusted, "完全信任", "当前连接的所有命令直接执行，包括修改和删除")
        modePicker.menu?.addItem(.separator())
        option(.suggest, "仅建议", "只聊天和生成命令，助手不会自动执行")
    }
    private func refreshModePicker() {
        let mode = model.agentMode
        guard let item = modePicker.itemArray.first(where: { $0.representedObject as? String == mode.rawValue }) else { return }
        modePicker.isEnabled = !model.isGenerating && model.environment?.target != nil && model.environment?.endpoint != "local:macOS"
        guard modePicker.selectedItem !== item || modePicker.toolTip != item.subtitle else { return }
        if modePicker.selectedItem !== item { modePicker.select(item) }
        // Keep the explanatory subtitle in the menu and the short title in the narrow composer.
        let label = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
        label.attributedTitle = item.attributedTitle
        (modePicker.cell as? NSPopUpButtonCell)?.menuItem = label
        modePicker.toolTip = item.subtitle
    }
    @objc private func modeChanged() {
        guard !model.isGenerating, let raw = modePicker.selectedItem?.representedObject as? String,
              let mode = AIAgentMode(rawValue: raw) else { refreshModePicker(); return }
        model.agentMode = mode
    }
    @objc private func providerChanged() {
        guard !model.isGenerating else { return }
        if let choice = providerPicker.selectedItem?.representedObject as? String, let split = choice.firstIndex(of: "|"), let id = UUID(uuidString: String(choice[..<split])) {
            model.selectModel(providerID: id, model: String(choice[choice.index(after: split)...]))
        } else if providerPicker.selectedItem?.title == "搜索／管理模型…" {
            guard view.window != nil, modelChooser == nil else { return }
            let chooser = AIModelChooser(store: model.store, client: AIClient()); modelChooser = chooser
            chooser.chooseInline(provider: model.provider, anchor: providerPicker) { [weak self] choice in
                guard let self, !ended else { return }
                if let (id, name) = choice { model.selectModel(providerID: id, model: name) }
                modelChooser = nil; pickerSignature = ""; refresh()
            }
        } else { showSettings() }
    }
    @objc private func runtimeChanged() { model.selectRuntime(runtimePicker.indexOfSelectedItem == 1) }
    private func chooseDirectory() {
        guard !model.isGenerating else { return }
        let menu = NSMenu()
        let follow = ActionMenuItem("跟随当前终端目录（默认）") { [weak self] in self?.model.followTerminalDirectory() }
        follow.state = model.isDirectoryFixed ? .off : .on; menu.addItem(follow)
        menu.addItem(ActionMenuItem("固定查询目录…") { [weak self] in self?.chooseFixedDirectory() })
        menu.popUp(positioning: nil, at: NSPoint(x: 12, y: view.bounds.height - 80), in: view)
    }
    private func chooseFixedDirectory() {
        guard !model.isGenerating, let target = model.environment?.target else { return }
        let field = NSTextField(string: model.confirmedDirectory ?? "")
        field.identifier = .init("Docklark.AI.Directory")
        field.placeholderString = "例如 /root、/home/demo 或 /var/log"; field.frame.size = NSSize(width: 480, height: 28)
        let alert = NSAlert(); alert.messageText = "固定 AI 工作目录"
        alert.informativeText = target.endpoint + "\n此对话将使用你指定的目录。可随时切回自动跟随当前终端；不会改变终端自身的目录。"
        alert.accessoryView = field; alert.addButton(withTitle: "使用此范围"); alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn, target == model.environment?.target {
            do { try model.confirmDirectory(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
            catch { model.setNotice(error.localizedDescription) }
        }
    }
    func refreshSession() { guard !ended, let workspace else { return }; model.follow(.capture(workspace)) }
    private func refresh() {
        guard !ended else { return }
        displayUpdates.cancel()
        let changedConversation = renderedID != model.activeID
        scroll.prepareContentUpdate(streaming: model.isGenerating, reset: changedConversation)
        if changedConversation {
            if let renderedID { drafts[renderedID] = input.string }
            renderedID = model.activeID; input.replaceDraft(with: renderedID.flatMap { drafts[$0] } ?? "")
            displayedMessageLimit = 40
            for row in messages.arrangedSubviews { messages.removeArrangedSubview(row); row.removeFromSuperview() }; rows = [:]
        }
        targetLabel.stringValue = (model.environment?.title ?? "") + " · " + (model.environment?.endpoint ?? toolText("未关联终端", "No terminal"))
        if let actual = model.verifiedForegroundTarget { targetLabel.stringValue += "\n实际目标：" + actual.username + "@" + actual.hostname }
        targetLabel.toolTip = toolText("这里显示连接入口；堡垒机、二次 SSH 或容器环境可能不同。", "This is the connection entry; a nested SSH, bastion or container may have a different environment.")
        runtimePicker.selectItem(at: model.usingCodex ? 1 : 0); runtimePicker.isEnabled = !model.isGenerating && !historyVisible
        historyButton?.isEnabled = !model.isGenerating
        let signature = (model.usingCodex ? "codex" : "builtin") + CodexConfiguration.shared.models.joined() + (model.provider.map { $0.id.uuidString + $0.model } ?? "") + model.store.configuration.providers.map { $0.id.uuidString + $0.name + model.store.modelIDs(for: $0).joined() }.joined()
        if signature != pickerSignature || providerPicker.numberOfItems == 0 {
            pickerSignature = signature; providerPicker.removeAllItems()
            if model.usingCodex {
                if let provider = model.provider {
                    let group = NSMenuItem(title: "Codex", action: nil, keyEquivalent: ""); group.isEnabled = false; group.image = AIProviderBrandView.icon("codex"); providerPicker.menu?.addItem(group)
                    let models = CodexConfiguration.shared.models.isEmpty ? [provider.model, "gpt-6.1-sol", "gpt-6-astra", "gpt-6.1-terra"] : CodexConfiguration.shared.models
                    var seen = Set<String>()
                    for name in ([provider.model] + models).filter({ seen.insert($0).inserted }) {
                        let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                        item.indentationLevel = 1; item.representedObject = provider.id.uuidString + "|" + name; providerPicker.menu?.addItem(item)
                        if name == provider.model { providerPicker.select(item) }
                    }
                }
                providerPicker.menu?.addItem(.separator()); providerPicker.addItem(withTitle: "Codex 设置…")
            } else {
            for provider in model.store.configuration.providers {
                if providerPicker.numberOfItems > 0 { providerPicker.menu?.addItem(.separator()) }
                let group = NSMenuItem(title: provider.name, action: nil, keyEquivalent: ""); group.isEnabled = false
                group.image = AIProviderBrandView.icon(AIProviderPreset.inferred(provider).id); providerPicker.menu?.addItem(group)
                let ids = model.store.modelIDs(for: provider)
                let recent = model.store.modelLibrary.recent[provider.id.uuidString] ?? []
                let favorite = model.store.modelLibrary.favorites[provider.id.uuidString] ?? []
                let selected = model.provider?.id == provider.id ? [model.provider!.model] : []
                var seen = Set<String>()
                for name in (selected + favorite + recent + [provider.model] + ids).filter({ provider.enabledModels?.contains($0) != false && seen.insert($0).inserted && !$0.isEmpty }) {
                    let item = NSMenuItem(title: (favorite.contains(name) ? "★ " : "") + name, action: nil, keyEquivalent: "")
                    item.representedObject = provider.id.uuidString + "|" + name; providerPicker.menu?.addItem(item)
                    item.indentationLevel = 1
                    if model.provider?.id == provider.id && model.provider?.model == name { providerPicker.select(item) }
                }
            }
            if model.store.configuration.providers.isEmpty { providerPicker.addItem(withTitle: "添加供应商…") }
            else { providerPicker.menu?.addItem(.separator()); providerPicker.addItem(withTitle: "搜索／管理模型…") }
            }
        }
        if let cell = providerPicker.cell as? NSPopUpButtonCell {
            let selected = NSMenuItem(title: model.provider?.model ?? "添加供应商…", action: nil, keyEquivalent: "")
            selected.image = AIProviderBrandView.icon(model.usingCodex ? "codex" : model.provider.map { AIProviderPreset.inferred($0).id } ?? "custom")
            cell.menuItem = selected
            providerPicker.toolTip = model.provider.map { $0.name + " · " + $0.model }
        }
        starters.isHidden = model.active?.messages.isEmpty != true
        refreshModePicker()
        providerPicker.isEnabled = !model.isGenerating; sendButton.isEnabled = true
        let sendLabel = model.isGenerating ? toolText("追加", "Add input") : toolText("发送", "Send")
        sendButton.title = sendLabel; sendButton.setAccessibilityLabel(sendLabel)
        sendButton.toolTip = model.isGenerating ? "追加想法；当前命令返回后结合补充继续" : "发送 · Enter"
        stopButton.isEnabled = model.isGenerating; stopButton.isHidden = !model.isGenerating; sendButton.isHidden = false; retryButton.isHidden = model.notice.isEmpty; retryButton.isEnabled = !model.isGenerating && model.active?.messages.contains(where: { $0.role == .user }) == true
        let content = model.activeID.flatMap { attachments[$0] } ?? ""
        contextLabel.stringValue = (model.isDirectoryFixed ? "固定目录 · " + (model.confirmedDirectory ?? "") : "跟随当前终端目录" + (model.confirmedDirectory.map { " · 上次 " + $0 } ?? "")) + (content.isEmpty ? "" : " · 附件 \(content.utf8.count) 字节")
        let currentFiles = model.activeID.flatMap { files[$0] } ?? []
        fileTray.update(currentFiles)
        capacityView.isHidden = model.provider == nil
        if let provider = model.provider { capacityView.update(model.contextUsage(draft: input.string, files: currentFiles), capacity: AIContextCapacity.window(provider), capacityEstimated: AIContextCapacity.isEstimated(provider)) }

        statusLabel.stringValue = model.notice
        statusRow.isHidden = model.notice.isEmpty || historyVisible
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
        if changedConversation { scroll.returnToLatest(animated: false) }
        else { scroll.contentDidChange() }
        historyBrowser.updateConnection(endpoint: model.environment?.endpoint, profileID: model.environment?.profileID, currentID: model.activeID)
        if historyVisible { historySurfaces.forEach { $0.isHidden = true } }
    }
    private func send() {
        guard !ended, let id = model.activeID else { return }
        if model.send(input.string, attachment: attachments[id] ?? "", includeEnvironment: basics.state == .on, files: files[id] ?? []) {
            input.replaceDraft(with: ""); drafts[id] = ""; attachments[id] = nil; files[id] = nil; refresh(); scroll.returnToLatest()
        }
    }
    func addFiles(_ urls: [URL], imagesOnly: Bool = false) {
        guard let id = model.activeID, !ended else { return }
        guard urls.count <= 8 else { model.setNotice("每次最多添加 8 个附件，请减少选择后重试。"); return }
        let token = UUID()
        attachmentTasks[token] = Task { [weak self] in
            let results = await Task.detached(priority: .userInitiated) { urls.prefix(8).map { url in Result { try AIAttachmentLoader.load(url, imageOnly: imagesOnly) } } }.value
            guard let self, !ended, !Task.isCancelled else { return }; attachmentTasks[token] = nil
            var added = files[id] ?? [], failures: [String] = []
            for result in results {
                switch result {
                case .success(let item):
                    do { try AIAttachment.validate(added + [item]); added.append(item) } catch { failures.append(error.localizedDescription) }
                case .failure(let error): failures.append((error as? AIError)?.localizedDescription ?? "文件无法读取。")
                }
            }
            files[id] = added
            if model.activeID == id { if !failures.isEmpty { model.setNotice(failures.joined(separator: "\n")) }; refresh() }
        }
    }
    private func chooseFiles(imagesOnly: Bool) {
        guard let window = view.window else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        if imagesOnly { panel.allowedContentTypes = [.image] }
        panel.message = imagesOnly ? "选择图片，也可将图片拖入或粘贴到输入区。" : "支持文本、代码、日志、PDF 和图片。PDF 仅附带可提取文字。"
        let id = model.activeID
        panel.beginSheetModal(for: window) { [weak self] response in guard let self, response == .OK, model.activeID == id else { return }; addFiles(panel.urls, imagesOnly: imagesOnly) }
    }
    private func acceptPasteboard(_ board: NSPasteboard) -> Bool {
        let urls = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty { addFiles(urls); return true }
        guard let data = board.data(forType: .png) ?? board.data(forType: .tiff), let id = model.activeID else { return false }
        do { let item = try AIAttachmentLoader.imageData(data); let next = (files[id] ?? []) + [item]; try AIAttachment.validate(next); files[id] = next; refresh() }
        catch { model.setNotice((error as? AIError)?.localizedDescription ?? AIError.invalidAttachment.localizedDescription) }
        return true
    }
    private func attachNote() {
        guard let window = view.window, let id = model.activeID else { return }
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 200)); editor.isRichText = false; editor.font = .systemFont(ofSize: 12)
        let alert = NSAlert(); alert.messageText = "添加文本片段"; alert.accessoryView = editor; alert.addButton(withTitle: "添加"); alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in guard let self, response == .alertFirstButtonReturn, model.activeID == id, !editor.string.isEmpty else { return }; appendContext(editor.string, label: "用户文本片段（仅作为资料）") }
    }
    private func attachHost() {
        guard let workspace else { return }
        let menu = NSMenu()
        for profile in workspace.store.value.connections {
            menu.addItem(ActionMenuItem(profile.name) { [weak self] in
                self?.appendContext("名称：" + profile.name + "\n入口：" + profile.username + "@" + profile.host + ":" + String(profile.port) + "\n此为用户引用的主机资料，不改变正在操作的终端目标；不包含凭据。", label: "引用主机（资料）")
            })
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 12, y: 110), in: view)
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
                let content = try await model.preview(question: question, attachment: attachment, includeEnvironment: includeEnvironment, files: model.activeID.flatMap { files[$0] } ?? [])
                guard !ended, !Task.isCancelled else { return }
                showContextPreview(content)
            } catch { model.setNotice((error as? AIError)?.localizedDescription ?? AIError.storageUnavailable.localizedDescription) }
        }
    }
    private func showContextPreview(_ content: String) {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 620, height: 340)); text.isEditable = false; text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.string = content
        text.isHorizontallyResizable = false; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
        let scroll = AIOverlayScrollView(frame: text.frame); scroll.documentView = text; scroll.hasVerticalScroller = true
        let alert = NSAlert(); alert.messageText = toolText("本轮上下文预览", "Context for this turn")
        alert.informativeText = toolText("以下按当前模型配置、问题和历史生成，认证密钥不在其中。修改问题、模型或会话后请重新预览。", "Prepared from the current model, question and history. Authentication secrets are excluded. Preview again after changing the question, model or session.")
        alert.accessoryView = scroll; alert.addButton(withTitle: toolText("关闭", "Close")); alert.runModal()
    }
    func showSettings() {
        if settings == nil { settings = AISettingsController(store: model.store) }
        settings?.present(showAgents: model.usingCodex)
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
        guard let target = model.environment?.target else { return }
        model.executeCommand(command, target: target, directory: model.isDirectoryFixed ? model.confirmedDirectory ?? "" : "", sourceTarget: source.target)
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
    private func toggleHistory() {
        guard !model.isGenerating else { return }
        if historyVisible { closeHistory(); return }
        historyVisible = true; historyBrowser.isHidden = false; refresh(); historyBrowser.reload()
        view.window?.makeFirstResponder(historyBrowser.search)
    }
    private func closeHistory() {
        guard historyVisible else { return }
        historyVisible = false; historyTask?.cancel(); historyBrowser.cancel(); historyBrowser.isHidden = true
        historySurfaces.forEach { $0.isHidden = false }; refresh()
    }
    private func openHistory(_ entry: AIHistorySummary) {
        guard !model.isGenerating else { return }
        historyTask?.cancel()
        let target = model.environment?.target, endpoint = model.environment?.endpoint, profile = model.environment?.profileID
        historyTask = Task { [weak self] in
            guard let self else { return }
            do {
                let conversation = try await model.store.history.load(entry.id)
                guard !ended, !Task.isCancelled, historyVisible, model.environment?.target == target,
                      model.environment?.endpoint == endpoint, model.environment?.profileID == profile else { return }
                if model.restore(conversation) { closeHistory() }
                else { historyBrowser.showPreview(conversation) }
            } catch {
                guard !ended, !Task.isCancelled else { return }; historyBrowser.showError(AIError.invalidHistory.localizedDescription)
            }
        }
    }
    func stop() {
        displayUpdates.cancel(); scroll.stopAnimation()
        attachmentTasks.values.forEach { $0.cancel() }; attachmentTasks = [:]
        ended = true; modelChooser?.close(); modelChooser = nil; historyTask?.cancel(); previewTask?.cancel(); settings?.close(); historyBrowser.cancel(); model.stopAll(); model.onChanged = nil
        input.isEditable = false; sendButton.isEnabled = false; stopButton.isEnabled = false; retryButton.isEnabled = false
        providerPicker.isEnabled = false; NotificationCenter.default.removeObserver(self)
    }
}

@MainActor
private final class AIComposerActionButton: ActionButton {
    // Native rounded buttons have invisible vertical alignment outsets. This
    // image-only control uses the full 44-point frame for layout and hit tests.
    override var alignmentRectInsets: NSEdgeInsets { .init() }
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
