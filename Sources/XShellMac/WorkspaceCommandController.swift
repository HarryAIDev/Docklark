import AppKit
import SessionCore

/// Exactly one composer per workspace window, outside every split controller.
@MainActor
final class WorkspaceCommandController: NSObject {
    static let recipientsChanged = Notification.Name("Docklark.CommandRecipientsChanged")
    weak var workspace: SessionWindowController?
    let view = WorkspaceBackgroundSurface(frame: NSRect(x: 0, y: 0, width: 1280, height: 72))
    let composer = CommandComposerView(frame: NSRect(x: 0, y: 0, width: 900, height: 22))
    let scopePicker = WorkspaceHoverPopUpButton(frame: .zero, pullsDown: false)
    let targetButton = WorkspaceHoverButton(title: L10n.text("workspace_command_controller.select_targets"), target: nil, action: nil)
    private let groups = WorkspaceHoverPopUpButton(frame: .zero, pullsDown: false)
    let quickBar = HorizontalBar(height: 30, overlayScrolling: true, row: ShortcutStackView())
    private(set) var quickCommandsBar: WorkspaceShortcutBar!
    var selectedCommandGroup: String? { groups.selectedItem?.representedObject as? String }
    private var inputRow: NSStackView!
    private(set) var toolsOverflow: HorizontalOverflowView!
    private(set) var inputOverflow: HorizontalOverflowView!
    private var rootStack: NSStackView!
    private var heightConstraint: NSLayoutConstraint!
    private var composerHeight: NSLayoutConstraint!
    private var expandedHeight: CGFloat = 26
    private var associatedProfileID: UUID?
    let temporaryScopeButton = WorkspaceHoverButton(title: L10n.text("workspace.temporary_target"), target: nil, action: nil)
    private let sendButton = WorkspaceHoverButton(title: L10n.text("common.send"), target: nil, action: nil)
    private(set) var scope: CommandSendScope = .activeSession
    private(set) var selectedSessionIDs = Set<UUID>()
    private var lastPlan: CommandDeliveryPlan?
    private var stagedPlan: CommandDeliveryPlan?
    private var stagedDanger = false
    private var historyEligible = true
    let history: CommandHistoryStore
    lazy var assistance = CommandAssistController(owner: self, history: history)
    let noHistory = NSButton(checkboxWithTitle: toolText("不记录", "No history"), target: nil, action: nil)
    var editHistoryCommand: ((QuickCommand) -> QuickCommand?)?
    private struct ScopeRequest {
        let scope: CommandSendScope
        let selected: Set<UUID>
    }
    private struct TerminalTarget {
        let sessionID: UUID
        let generation: UUID
        let paneID: UUID
    }
    private var stagedRequest: ScopeRequest?
    var hasTemporaryScope: Bool { stagedRequest != nil }
    var preferredHeight: Double {
        workspace?.viewPreferences.isVisible(.composer) == false ? 0 : Double(expandedHeight + 12)
    }
    var workspaceProvider: () -> [SessionWindowController] = { SessionMoveCoordinator.shared.registeredWorkspaces }
    // Test injection avoids dismissing a real modal dialog from a test runner.
    var approveDelivery: ((String, String) -> Bool)?
    var reportMessage: (String, String) -> Void = { message($0, $1) }

    init(workspace: SessionWindowController, history: CommandHistoryStore = .shared) {
        self.workspace = workspace; self.history = history
        super.init()
        buildInterface(); reloadCatalog(); refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(recipientsDidChange),
                                               name: Self.recipientsChanged, object: nil)
    }
    func stop() {
        assistance.dispose()
        if let id = workspace?.workspaceID { for (_, session) in members { session.broadcastSources.removeValue(forKey: id) } }
        NotificationCenter.default.removeObserver(self); composer.resetUndoHistory()
    }
    @objc private func recipientsDidChange() { refresh() }

    private func buildInterface() {
        view.identifier = NSUserInterfaceItemIdentifier("Docklark.SharedComposer")
        scopePicker.addItems(withTitles: CommandSendScope.allCases.map(\.title))
        scopePicker.target = self; scopePicker.action = #selector(scopeChanged)
        scopePicker.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 244 : 158).isActive = true
        scopePicker.setAccessibilityLabel(L10n.text("workspace_command_controller.command_delivery_scope"))
        targetButton.bezelStyle = .rounded; targetButton.target = self; targetButton.action = #selector(chooseTargets)
        targetButton.setAccessibilityLabel(L10n.text("workspace_command_controller.choose_command_recipient_windows_and_sessions"))
        groups.target = self; groups.action = #selector(groupChanged)
        groups.identifier = NSUserInterfaceItemIdentifier("Docklark.Workspace.CommandGroups")
        groups.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 132 : 112).isActive = true
        let manage = ActionButton(L10n.text("workspace_command_controller.manage_commands")) { [weak self] in self?.workspace?.onManageCommands?() }
        manage.hoverFeedback.enabled = true
        quickBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        quickBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 108).isActive = true
        manage.setContentCompressionResistancePriority(.required, for: .horizontal)
        quickBar.scrollsVerticallyToHorizontally = true
        quickBar.coordinatesButtonHover = true
        quickBar.contextMenuProvider = { [weak self] in self?.makeCommandMenu(nil) ?? NSMenu() }
        quickCommandsBar = WorkspaceShortcutBar(id: .quickCommands, list: quickBar, leading: [groups], trailing: [manage], height: 34, workspace: workspace!)
        quickCommandsBar.tools.identifier = NSUserInterfaceItemIdentifier("Docklark.QuickCommandRow")
        toolsOverflow = quickCommandsBar.overflow
        composer.minSize = .zero; composer.isRichText = false; composer.allowsUndo = true
        composer.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        composer.isAutomaticQuoteSubstitutionEnabled = false; composer.isAutomaticDashSubstitutionEnabled = false
        composer.isVerticallyResizable = true; composer.isHorizontallyResizable = false; composer.autoresizingMask = [.width]
        composer.textContainerInset = NSSize(width: 4, height: 3)
        composer.textContainer?.widthTracksTextView = true; composer.textContainer?.heightTracksTextView = false
        composer.textContainer?.containerSize.height = CGFloat.greatestFiniteMagnitude
        composer.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        composer.onSubmit = { [weak self] in self?.sendComposer() }
        composer.onHistory = { [weak self] in guard let self else { return }; self.assistance.show(.history, anchor: self.composer) }
        composer.onCompletion = { [weak self] in guard let self else { return }; self.assistance.show(.completion, anchor: self.composer) }
        composer.onDraftEdited = { [weak self] in
            guard let self else { return }
            if self.composer.string.isEmpty { self.historyEligible = true }
            if self.assistance.isShown { self.assistance.close() }
        }
        composer.onCancel = { [weak self] in
            guard self?.hasTemporaryScope == true else { return false }
            self?.cancelTemporaryCommand(); return true
        }
        composer.toolTip = L10n.text("workspace_command_controller.enter_sends_and_executes_shift_enter_inserts_a_newline")
        let scroll = NSScrollView(); scroll.documentView = composer; scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        composerHeight = scroll.heightAnchor.constraint(equalToConstant: 26); composerHeight.isActive = true
        scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        sendButton.bezelStyle = .rounded; sendButton.target = self; sendButton.action = #selector(submit)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        sendButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        targetButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        scroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopePicker.setContentCompressionResistancePriority(.required, for: .horizontal)
        temporaryScopeButton.bezelStyle = .rounded; temporaryScopeButton.controlSize = .small
        temporaryScopeButton.target = self; temporaryScopeButton.action = #selector(cancelTemporaryCommand)
        temporaryScopeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let historyButton = ActionButton(toolText("历史", "History")) { [weak self] in
            guard let self else { return }; self.assistance.show(.history, anchor: self.composer)
        }
        historyButton.hoverFeedback.enabled = true
        historyButton.identifier = .init("Docklark.Composer.History"); historyButton.toolTip = toolText("本次运行历史 · Ctrl+R", "History for this run · Ctrl+R")
        let completionButton = ActionButton(toolText("补全", "Complete")) { [weak self] in
            guard let self else { return }; self.assistance.show(.completion, anchor: self.composer)
        }
        completionButton.hoverFeedback.enabled = true
        completionButton.identifier = .init("Docklark.Composer.Completion"); completionButton.toolTip = toolText("命令或远端路径 · Tab", "Commands or remote paths · Tab")
        noHistory.refusesFirstResponder = true; noHistory.font = .systemFont(ofSize: 11)
        noHistory.identifier = .init("Docklark.Composer.NoHistory")
        let expand = ActionButton("↕") { [weak self] in self?.chooseComposerHeight() }
        expand.hoverFeedback.enabled = true
        expand.setAccessibilityLabel(toolText("调整命令区高度", "Resize command composer"))
        let input = NSStackView(views: [scopePicker, targetButton, temporaryScopeButton, scroll, expand, historyButton, completionButton, noHistory, sendButton])
        inputRow = input
        input.identifier = NSUserInterfaceItemIdentifier("Docklark.ComposerInputRow")
        input.orientation = .horizontal; input.alignment = .centerY; input.distribution = .fill
        input.detachesHiddenViews = true; input.spacing = 6
        input.setClippingResistancePriority(.required, for: .horizontal)
        inputOverflow = HorizontalOverflowView(content: input, height: 28)
        let root = NSStackView(views: [inputOverflow!]); root.orientation = .vertical; root.alignment = .leading
        rootStack = root; root.detachesHiddenViews = true
        root.spacing = 4; root.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        inputOverflow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -16).isActive = true
        pin(root, to: view)
        heightConstraint = view.heightAnchor.constraint(equalToConstant: 38); heightConstraint.isActive = true
        applyVisibility()
    }
    func applyVisibility() {
        guard let preferences = workspace?.viewPreferences, inputRow != nil else { return }
        inputRow.isHidden = !preferences.isVisible(.composer)
        inputOverflow.isHidden = inputRow.isHidden
        view.isHidden = inputRow.isHidden
        heightConstraint.constant = preferredHeight
        rootStack.spacing = 0
        rootStack.edgeInsets = view.isHidden ? .init() : NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
    }

    private var workspaces: [SessionWindowController] {
        var values = workspaceProvider()
        if let workspace, !values.contains(where: { $0 === workspace }) { values.append(workspace) }
        return values.filter(\.acceptsCommandRouting).sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString }
    }
    private var members: [(SessionWindowController, SSHSession)] {
        workspaces.flatMap { window in window.sessions.map { (window, $0) } }
    }
    func currentPlan() -> CommandDeliveryPlan? { makePlan(stagedRequest) }
    private func makePlan(_ request: ScopeRequest?) -> CommandDeliveryPlan? {
        guard let workspace, workspace.acceptsCommandRouting else { return nil }
        let candidates = members.map { window, session in
            CommandRecipient(sessionID: session.id, windowID: window.workspaceID, generation: session.inputGeneration,
                             isRemote: !session.isAuxiliaryTool && (session.state.isRemote || session.state == .switching),
                             canSend: window.window?.attachedSheet == nil && session.canSendCommands,
                             paneID: window.layout.containing(session.id)?.id,
                             isVisible: window.layout.containing(session.id)?.selected == session.id)
        }
        return CommandDeliveryPlan(scope: request?.scope ?? scope, windowID: workspace.workspaceID, activeSession: workspace.selected?.id,
                                   selected: request?.selected ?? selectedSessionIDs, candidates: candidates, activePane: workspace.layout.activePane)
    }
    private func clearDraft() {
        assistance.close(); historyEligible = true
        composer.replaceDraft(with: ""); stagedDanger = false; stagedPlan = nil; stagedRequest = nil
    }
    /// Keyboard navigation keeps the draft with its original recipients. Reuse the
    /// visible temporary-target UI instead of silently retargeting text to another host.
    func preserveDraftForTabNavigation() {
        refresh()
        guard !composer.string.isEmpty, let previous = lastPlan,
              [.activeSession, .currentPane, .visibleSessions].contains(previous.scope) else { return }
        let request = ScopeRequest(scope: .selectedSessions, selected: Set(previous.recipients.map(\.sessionID)))
        guard let plan = makePlan(request), let workspace else { return }
        let expected = CommandDeliveryPlan(scope: .selectedSessions, windowID: workspace.workspaceID,
            activeSession: nil, selected: request.selected, candidates: previous.recipients)
        guard expected.hasSameTargets(as: plan) else { return }
        stagedRequest = request; stagedPlan = plan; lastPlan = plan
        refresh()
    }
    @objc func cancelTemporaryCommand() { clearDraft(); lastPlan = nil; refresh() }
    func setScope(_ value: CommandSendScope) {
        if stagedRequest != nil { clearDraft(); lastPlan = nil }
        scope = value; scopePicker.selectItem(at: value.rawValue); refresh()
    }
    func setSelectedSessions(_ ids: Set<UUID>) { selectedSessionIDs = ids; if stagedRequest != nil { clearDraft() }; refresh() }
    @objc private func scopeChanged() {
        guard let value = CommandSendScope(rawValue: scopePicker.indexOfSelectedItem) else { return }
        setScope(value)
    }
    func refresh() {
        let profile = workspace?.selected.flatMap { selected in workspace?.store.value.connections.first { $0.id == selected.profile.id } }
        if profile?.id != associatedProfileID {
            associatedProfileID = profile?.id
            if let group = profile?.workbench?.commandGroup,
               let item = groups.itemArray.first(where: { $0.representedObject as? String == group }) { groups.select(item); renderCommands() }
        }
        var plan = currentPlan()
        if let lastPlan {
            if plan.map({ !lastPlan.hasSameTargets(as: $0) }) ?? true { clearDraft(); plan = currentPlan() }
        }
        if assistance.isShown, plan == nil { assistance.close() }
        lastPlan = plan
        let effectiveScope = stagedRequest?.scope ?? scope
        scopePicker.selectItem(at: effectiveScope.rawValue)
        temporaryScopeButton.isHidden = stagedRequest == nil
        targetButton.isHidden = effectiveScope != .selectedSessions || stagedRequest != nil
        targetButton.isEnabled = effectiveScope == .selectedSessions
        targetButton.title = selectedSessionIDs.isEmpty ? L10n.text("workspace_command_controller.select_targets") : L10n.text("workspace_command_controller.selected", "\(selectedSessionIDs.count)")
        let count = plan?.recipients.count ?? 0
        for (index, value) in CommandSendScope.allCases.enumerated() { scopePicker.item(at: index)?.title = value.title }
        if let item = scopePicker.selectedItem {
            let name = count == 1 ? members.first(where: { $0.1.id == plan?.recipients.first?.sessionID })?.1.displayName : nil
            item.title += " · " + (name ?? String(count))
        }
        sendButton.title = count > 1 ? L10n.text("workspace_command_controller.send_to", "\(count)") : L10n.text("common.send")
        sendButton.isEnabled = plan?.canSend == true
        // A draft may be composed while temporarily busy, but never sent into authentication.
        composer.isEditable = workspace?.acceptsCommandRouting == true
        let ids = Set(plan?.recipients.map(\.sessionID) ?? [])
        if let source = workspace?.workspaceID {
            for (_, session) in members {
                if effectiveScope != .activeSession && ids.contains(session.id) {
                    session.broadcastSources[source] = { [weak self] in self?.setScope(.activeSession) }
                } else { session.broadcastSources.removeValue(forKey: source) }
            }
        }
        let details = members.filter { ids.contains($0.1.id) }.map { window, session in
            "\(WorkspaceMenuRules.displayTitle(window.window?.title ?? L10n.text("common.workspace_windows"))) / \(WorkspaceMenuRules.displayTitle(session.displayName)) · \(session.endpointLabel)"
        }.joined(separator: "\n")
        scopePicker.toolTip = effectiveScope.title + L10n.plural("workspace_command_controller.targets_n", count: count) + details +
            L10n.text("workspace_command_controller.nwindow_wide_scopes_include_ssh_sessions_only_excluding_local")
        temporaryScopeButton.toolTip = L10n.text("workspace.cancel_temporary_target") + "\n" + (scopePicker.toolTip ?? "")
        sendButton.toolTip = plan?.canSend == true ? L10n.text("workspace_command_controller.enter_sends_and_executes_only_quick_commands_marked_as") : L10n.text("workspace_command_controller.targets_are_missing_authenticating_transferring_files_or_have_an")
    }

    @objc private func chooseTargets() {
        let menu = NSMenu(); menu.autoenablesItems = false
        menu.addItem(ActionMenuItem(L10n.text("workspace_command_controller.clear_selection")) { [weak self] in self?.setSelectedSessions([]) })
        menu.addItem(.separator())
        for window in workspaces where !window.sessions.isEmpty {
            let ids = Set(window.sessions.map(\.id))
            let all = ActionMenuItem(L10n.text("workspace_command_controller.window") + WorkspaceMenuRules.displayTitle(window.window?.title ?? L10n.text("common.workspace_windows")) + L10n.text("workspace_command_controller.all_sessions")) { [weak self] in
                guard let self else { return }
                // Snapshot only the sessions shown in this menu, not new sessions joining later.
                if ids.isSubset(of: self.selectedSessionIDs) { self.selectedSessionIDs.subtract(ids) }
                else { self.selectedSessionIDs.formUnion(ids) }
                self.refresh()
            }
            all.state = ids.isSubset(of: selectedSessionIDs) ? .on : (ids.isDisjoint(with: selectedSessionIDs) ? .off : .mixed)
            menu.addItem(all)
            for session in window.sessions {
                let id = session.id
                let item = ActionMenuItem("    " + WorkspaceMenuRules.displayTitle(session.displayName) + " · " + session.endpointLabel) { [weak self] in
                    guard let self else { return }
                    if self.selectedSessionIDs.contains(id) { self.selectedSessionIDs.remove(id) }
                    else { self.selectedSessionIDs.insert(id) }
                    self.refresh()
                }
                item.state = selectedSessionIDs.contains(id) ? .on : .off; menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: targetButton.bounds.height), in: targetButton)
    }

    func reloadCatalog() {
        let old = groups.selectedItem?.representedObject as? String
        CommandGroupDialogs.populate(groups, groups: workspace?.store.value.allCommandGroups ?? [], selected: old)
        let all = NSMenuItem(title: L10n.text("workspace_command_controller.all_commands"), action: nil, keyEquivalent: "")
        groups.menu?.insertItem(all, at: 0)
        if let old, let item = groups.itemArray.first(where: { $0.representedObject as? String == old }) { groups.select(item) }
        else { groups.select(all) }
        renderCommands()
    }
    @objc private func groupChanged() { renderCommands() }
    private func renderCommands() {
        let group = groups.selectedItem?.representedObject as? String
        let commands = (workspace?.store.value.commands ?? []).filter { group == nil || $0.group == group }.enumerated().sorted {
            if ($0.element.pinned == true) != ($1.element.pinned == true) { return $0.element.pinned == true }; return $0.offset < $1.offset
        }.map(\.element)
        let buttons: [NSView] = commands.map { command in
            let button = ActionButton((command.dangerous ? "⚠ " : "") + command.name) { [weak self] in self?.useCommand(command) }
            button.refusesFirstResponder = true
            button.shortcutID = command.id
            button.identifier = NSUserInterfaceItemIdentifier("Docklark.QuickCommand." + command.id.uuidString)
            button.prepareInvocation = { [weak self] in self?.prepareQuickCommand(command) ?? {} }
            button.trackDrag = { [weak self, weak button] event, click in
                guard let self, let workspace = self.workspace, let button else { return }
                WorkspaceShortcutDrag(workspace: workspace, payload: .command(command, group: group)).track(event, button: button, click: click)
            }
            button.hoverFeedback.enabled = true
            button.contextMenuProvider = { [weak self] in self?.makeCommandMenu(command.id) ?? NSMenu() }
            button.tooltipFeedback.textProvider = { [weak self] in
                guard let self, let current = self.workspace?.store.value.commands.first(where: { $0.id == command.id }) else { return nil }
                return self.quickCommandTooltip(current)
            }
            return button
        }
        quickBar.replace(buttons.isEmpty ? [label(L10n.text("workspace_command_controller.add_quick_commands_in_manage_commands"), small: true)] : buttons)
    }
    func makeCommandMenu(_ id: UUID?) -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        guard let workspace else { return menu }
        let command = id.flatMap { key in workspace.store.value.commands.first { $0.id == key } }
        let writable = workspace.store.loadError == nil
        if let command {
            let execution = NSMenu(title: L10n.text("workspace.use_command_to")); execution.autoenablesItems = false
            for scope in CommandSendScope.allCases {
                let item = ActionMenuItem(scope.title) { [weak self] in
                    guard let self, let current = self.workspace?.store.value.commands.first(where: { $0.id == command.id }) else { return }
                    if scope == .selectedSessions { self.chooseTemporaryTargets(for: current) }
                    else { self.useCommand(current, scope: scope) }
                }
                item.isEnabled = command.secretReference != nil ? false : scope == .selectedSessions ? !members.isEmpty :
                    makePlan(ScopeRequest(scope: scope, selected: []))?.canSend == true
                execution.addItem(item)
            }
            let parent = NSMenuItem(title: execution.title, action: nil, keyEquivalent: ""); parent.submenu = execution; menu.addItem(parent)
            menu.addItem(.separator())
            let edit = ActionMenuItem(L10n.text("workspace.edit_command")) { [weak self] in self?.editQuickCommand(command.id) }
            edit.isEnabled = writable; menu.addItem(edit)
            let copy = ActionMenuItem(L10n.text("common.duplicate")) { [weak self] in self?.duplicateQuickCommand(command.id) }
            copy.isEnabled = writable; menu.addItem(copy)
            if command.secretReference == nil {
                menu.addItem(ActionMenuItem(toolText("转换为敏感片段…", "Convert to sensitive snippet…")) { [weak workspace] in if let workspace { SensitiveSnippet.migrate(command, store: workspace.store) } })
            }
            let remove = ActionMenuItem(L10n.text("common.delete")) { [weak self] in self?.deleteQuickCommand(command.id) }
            remove.isEnabled = writable; menu.addItem(remove)
            menu.addItem(.separator())
        }
        let add = ActionMenuItem(L10n.text("catalog_store.new_quick_command")) { [weak self] in self?.editQuickCommand(nil) }
        add.isEnabled = writable; menu.addItem(add)
        menu.addItem(ActionMenuItem(toolText("新建敏感片段…", "New sensitive snippet…")) { [weak workspace] in if let workspace { SensitiveSnippet.edit(store: workspace.store) } })
        menu.addItem(ActionMenuItem(L10n.text("workspace_command_controller.manage_commands")) { [weak self] in self?.workspace?.onManageCommands?() })
        return menu
    }
    private func editQuickCommand(_ id: UUID?) {
        guard let store = workspace?.store else { return }
        let existing = id.flatMap { key in store.value.commands.first { $0.id == key } }
        guard id == nil || existing != nil else { return }
        let group = groups.selectedItem?.representedObject as? String ?? CommandGroup.defaultName
        if let command = editCommand(store: store, existing: existing, defaultGroup: group) { _ = store.upsert(command) }
    }
    private func duplicateQuickCommand(_ id: UUID) {
        guard let store = workspace?.store, var command = store.value.commands.first(where: { $0.id == id }) else { return }
        command.id = UUID(); command.name = String(command.name.prefix(60)) + L10n.text("common.copy_2")
        _ = store.upsert(command)
    }
    private func deleteQuickCommand(_ id: UUID) {
        guard let store = workspace?.store, let command = store.value.commands.first(where: { $0.id == id }),
              confirm(L10n.text("workspace.delete_command"), command.name, accept: L10n.text("common.delete")) else { return }
        _ = store.modify { $0.commands.removeAll { $0.id == id } }
    }
    private func chooseTemporaryTargets(for command: QuickCommand) {
        var choices: [(UUID, NSButton)] = []
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        for window in workspaces where !window.sessions.isEmpty {
            let buttons = window.sessions.map { session in
                let button = NSButton(checkboxWithTitle: WorkspaceMenuRules.displayTitle(session.displayName) + " · " + session.endpointLabel, target: nil, action: nil)
                button.state = selectedSessionIDs.contains(session.id) ? .on : .off
                choices.append((session.id, button)); return button
            }
            let all = ActionButton(WorkspaceMenuRules.displayTitle(window.window?.title ?? "") + " · " + L10n.text("workspace.select_window_targets")) {
                let state: NSControl.StateValue = buttons.allSatisfy { $0.state == .on } ? .off : .on
                buttons.forEach { $0.state = state }
            }
            stack.addArrangedSubview(all); buttons.forEach { stack.addArrangedSubview($0) }
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: 300))
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        stack.translatesAutoresizingMaskIntoConstraints = false; scroll.documentView = stack
        stack.widthAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.widthAnchor).isActive = true
        let alert = NSAlert(); alert.messageText = L10n.text("workspace.select_command_targets")
        alert.informativeText = command.name + " · " + command.mode.title; alert.accessoryView = scroll
        alert.addButton(withTitle: command.mode.title); alert.addButton(withTitle: L10n.text("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let selected = Set(choices.filter { $0.1.state == .on }.map(\.0))
        guard !selected.isEmpty else { return }
        useCommand(command, scope: .selectedSessions, selected: selected)
    }
    func useCommand(_ command: QuickCommand) {
        prepareQuickCommand(command)()
    }
    private func quickCommandTarget() -> TerminalTarget? {
        guard let workspace, let terminal = workspace.window?.firstResponder as? DocklarkTerminalView,
              let session = workspace.sessions.first(where: { $0.terminal === terminal }),
              let pane = workspace.layout.containing(session.id), pane.selected == session.id else { return nil }
        return TerminalTarget(sessionID: session.id, generation: session.inputGeneration, paneID: pane.id)
    }
    func quickCommandTooltip(_ command: QuickCommand) -> String {
        if command.secretReference != nil { return command.name + "\n" + CommandGroup.displayName(command.group) + "\n" + toolText("敏感片段 · 仅向当前终端发送 · 内容隐藏", "Sensitive snippet · current terminal only · value hidden") }
        let target = quickCommandTarget()
        let stages = target == nil || command.mode == .preview
        let available = target.map { target in focusedSession(for: target).map { stages || $0.canAcceptInput } ?? false } ?? true
        var action = !available ? L10n.text("quick_tooltip.unavailable")
            : stages ? L10n.text("quick_tooltip.stage")
            : L10n.text(command.mode == .execute ? "quick_tooltip.execute" : "quick_tooltip.send")
        if available {
            if command.dangerous && !stages { action = L10n.text("quick_tooltip.confirm", action) }
            if command.templateEnabled == true { action = L10n.text("quick_tooltip.parameters", action) }
        }
        return L10n.text("quick_tooltip.content", command.name, CommandGroup.displayName(command.group), action, command.text)
    }
    /// Capture at mouse-down, or immediately for accessibility/programmatic activation.
    func prepareQuickCommand(_ command: QuickCommand) -> () -> Void {
        let target = quickCommandTarget()
        return { [weak self] in self?.useQuickCommand(command, target: target) }
    }
    private func focusedSession(for target: TerminalTarget) -> SSHSession? {
        guard let workspace, workspace.acceptsCommandRouting, let window = workspace.window,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              let session = workspace.session(target.sessionID), session.ownerWindow === window,
              session.terminal.window === window, window.firstResponder === session.terminal,
              session.inputGeneration == target.generation,
              let pane = workspace.layout.containing(session.id), pane.id == target.paneID, pane.selected == session.id else { return nil }
        return session
    }
    private func useQuickCommand(_ original: QuickCommand, target: TerminalTarget?) {
        if original.secretReference != nil {
            guard let target, let session = focusedSession(for: target), let store = workspace?.store else {
                reportMessage(toolText("请选择目标终端", "Focus the target terminal"), toolText("敏感片段仅允许显式发送到当前单一终端。", "Sensitive snippets can only be sent explicitly to the current terminal.")); return
            }
            SensitiveSnippet.send(original, to: session, store: store); return
        }
        guard let command = resolveParameters(original) else { return }
        guard let target else {
            // Composer focus (or no recognized input focus) always stages a draft.
            stageCommand(command, request: stagedRequest); return
        }
        guard let session = focusedSession(for: target) else {
            reportMessage(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.a_session_reconnected_closed_became_busy_or_the_delivery")); return
        }
        if command.mode == .preview {
            stageCommand(command, request: ScopeRequest(scope: .selectedSessions, selected: [session.id])); return
        }
        guard session.canAcceptInput else {
            reportMessage(L10n.text("common.command_not_sent"), L10n.text("ssh_session.the_terminal_cannot_accept_input_a_transfer_is_active")); return
        }
        let execute = command.mode == .execute
        guard validateText(command.text, execute: execute),
              confirmDelivery(command.text, execute: execute, required: command.dangerous, dangerous: command.dangerous, targets: [session]) else { return }
        // A confirmation can reconnect, close, move or refocus a session. Never retarget.
        guard focusedSession(for: target) === session, session.canAcceptInput else {
            reportMessage(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.a_session_reconnected_closed_became_busy_or_the_delivery")); refresh(); return
        }
        do {
            if try !session.sendInteractiveInput(command.text, execute: execute, expectedGeneration: target.generation) {
                reportMessage(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.no_commands_were_added_to_the_send_queue"))
            }
        } catch { reportMessage(L10n.text("common.command_not_sent"), error.localizedDescription) }
    }
    private func stageCommand(_ original: QuickCommand, request: ScopeRequest?) {
        guard original.secretReference == nil else { return }
        guard let command = resolveParameters(original, request: request) else { return }
        guard let plan = makePlan(request) else { return }
        stagedRequest = request; composer.replaceDraft(with: command.text); stagedPlan = plan; stagedDanger = command.dangerous; lastPlan = plan
        historyEligible = false
        workspace?.focusComposer(); refresh()
    }
    struct DropTarget: Equatable {
        let windowID: UUID
        let paneID: UUID
        let sessionID: UUID
        let generation: UUID
    }
    func dropTarget(in paneID: UUID) -> DropTarget? {
        guard let workspace, let id = workspace.layout.pane(paneID)?.selected,
              let session = workspace.session(id) else { return nil }
        return DropTarget(windowID: workspace.workspaceID, paneID: paneID, sessionID: id, generation: session.inputGeneration)
    }
    func sessionForDrop(_ target: DropTarget) -> SSHSession? {
        guard let workspace, workspace.workspaceID == target.windowID, workspace.acceptsCommandRouting,
              let window = workspace.window, window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              workspace.layout.pane(target.paneID)?.selected == target.sessionID,
              let session = workspace.session(target.sessionID), session.ownerWindow === window,
              session.terminal.window === window, session.inputGeneration == target.generation,
              session.canAcceptInput else { return nil }
        return session
    }
    /// Dropping explicitly chooses a terminal; it must not consult prior focus or broadcast scope.
    @discardableResult
    func insertDroppedCommand(_ original: QuickCommand, target: DropTarget, sourceIsCurrent: () -> Bool = { true }) -> Bool {
        guard let command = resolveParameters(original) else { return false }
        guard sourceIsCurrent(), let session = sessionForDrop(target), let workspace else { return false }
        if command.text.contains("\n") {
            guard validateText(command.text, execute: true), sourceIsCurrent(), sessionForDrop(target) === session else { return false }
            workspace.window?.makeKeyAndOrderFront(nil); workspace.select(session.id)
            stageCommand(command, request: ScopeRequest(scope: .selectedSessions, selected: [session.id]))
            return true
        }
        guard validateText(command.text, execute: false),
              confirmDelivery(command.text, execute: false, required: command.dangerous, dangerous: command.dangerous, targets: [session]),
              sourceIsCurrent(), sessionForDrop(target) === session else { return false }
        do {
            guard try session.sendInteractiveInput(command.text, execute: false, expectedGeneration: target.generation) else { return false }
            workspace.window?.makeKeyAndOrderFront(nil); workspace.select(session.id); workspace.window?.makeFirstResponder(session.terminal)
            return true
        } catch { reportMessage(L10n.text("common.command_not_sent"), error.localizedDescription); return false }
    }
    func useCommand(_ command: QuickCommand, scope: CommandSendScope, selected: Set<UUID> = []) {
        useCommand(command, request: ScopeRequest(scope: scope, selected: selected))
    }
    private func useCommand(_ original: QuickCommand, request: ScopeRequest?) {
        if original.secretReference != nil {
            guard request?.scope == .activeSession, let workspace, let session = workspace.selected else { return }
            SensitiveSnippet.send(original, to: session, store: workspace.store); return
        }
        guard let command = resolveParameters(original) else { return }
        guard let plan = makePlan(request), plan.canSend else { reportMessage(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.select_a_target_session_that_can_accept_input_first")); return }
        if command.mode == .preview {
            stageCommand(command, request: request)
        } else { _ = deliver(command.text, execute: command.mode == .execute, dangerous: command.dangerous, plan: plan, request: request) }
    }
    private func resolveParameters(_ original: QuickCommand, request: ScopeRequest? = nil) -> QuickCommand? {
        guard original.templateEnabled == true else { return original }
        let expected = makePlan(request)
        let names = CommandTemplate.names(in: original.text)
        guard !names.isEmpty else { return original }
        let definitions = original.parameters ?? []
        let fields: [(String, NSTextField)] = names.map { name in
            let field: NSTextField = definitions.first(where: { $0.name == name })?.sensitive == true ? NSSecureTextField() : NSTextField()
            field.frame.size = NSSize(width: 360, height: 25); return (name, field)
        }
        let alert = NSAlert(); alert.messageText = original.name
        alert.informativeText = toolText("参数只用于本次发送。", "Values are used only for this send.")
        alert.accessoryView = NSGridView(views: fields.map { [label($0.0), $0.1] })
        alert.addButton(withTitle: toolText("预览", "Preview")); alert.addButton(withTitle: toolText("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        do {
            let values = Dictionary(uniqueKeysWithValues: fields.map { ($0.0, $0.1.stringValue) })
            var result = original; result.text = try CommandTemplate.render(original.text, parameters: definitions, values: values)
            if definitions.contains(where: \.sensitive) { for (_, session) in members { session.workbench?.pauseLogging() } }
            result.templateEnabled = false; result.parameters = nil; try result.validate()
            let redacted = values.mapValues { $0 }
            var previewValues = redacted
            for definition in definitions where definition.sensitive { previewValues[definition.name] = "••••••" }
            let preview = try CommandTemplate.render(original.text, parameters: definitions, values: previewValues)
            guard confirm(toolText("确认参数与发送范围", "Confirm parameters and recipients"), (scopePicker.toolTip ?? scopePicker.titleOfSelectedItem ?? "") + "\n\n" + preview, accept: toolText("使用此命令", "Use command")) else { return nil }
            guard let expected, let current = makePlan(request), expected.hasSameTargets(as: current) else {
                reportMessage(toolText("目标已变化", "Recipients changed"), toolText("请重新选择会话后发送。", "Choose the session again before sending.")); return nil
            }
            return result
        } catch { reportMessage(toolText("参数无效", "Invalid parameters"), error.localizedDescription); return nil }
    }
    @objc private func submit() { sendComposer() }
    private func chooseComposerHeight() {
        let menu = NSMenu()
        for height: CGFloat in [26, 90, 150, 220] {
            menu.addItem(ActionMenuItem(height == 26 ? toolText("单行", "Single line") : "\(Int(height)) pt") { [weak self] in
                guard let self else { return }; expandedHeight = height; composerHeight.constant = height
                inputOverflow.resizeHeight(height + 2); heightConstraint.constant = preferredHeight; workspace?.window?.makeFirstResponder(composer)
            })
        }
        menu.popUp(positioning: nil, at: .zero, in: composer)
    }
    func sendComposer() {
        guard !composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let plan = currentPlan(), let previous = stagedPlan ?? lastPlan, previous.hasSameTargets(as: plan) else {
            reportMessage(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.the_delivery_scope_or_connection_changed_confirm_your_targets")); refresh(); return
        }
        let text = composer.string, record = historyEligible && noHistory.state != .on, dangerous = stagedDanger
        if deliver(text, execute: true, dangerous: dangerous, plan: plan, request: stagedRequest) {
            let ids = Set(plan.recipients.map(\.sessionID))
            history.record(text, targets: members.filter { ids.contains($0.1.id) }.map { $0.1.endpointLabel }, dangerous: dangerous, allowed: record)
            clearDraft(); composer.scrollRangeToVisible(NSRange(location: 0, length: 0)); refresh()
        }
    }
    func loadHistoryEntry(_ entry: CommandHistoryEntry, expected: CommandDeliveryPlan) {
        guard let current = currentPlan(), expected.hasSameTargets(as: current) else { return }
        composer.replaceDraft(with: entry.text); stagedPlan = current; stagedDanger = entry.dangerous; historyEligible = true
        workspace?.focusComposer(); refresh()
    }
    func loadSuggestedCommand(_ command: QuickCommand, expected: CommandDeliveryPlan) {
        guard let current = currentPlan(), expected.hasSameTargets(as: current) else { return }
        stageCommand(command, request: stagedRequest)
    }
    func loadPathCompletion(_ text: String, expected: CommandDeliveryPlan) {
        guard let current = currentPlan(), expected.hasSameTargets(as: current) else { return }
        composer.replaceDraft(with: text); stagedPlan = current; workspace?.focusComposer(); refresh()
    }
    func saveHistoryAsQuickCommand(_ entry: CommandHistoryEntry) {
        guard let store = workspace?.store else { return }
        let initial = QuickCommand(name: String(entry.text.split(separator: "\n").first?.prefix(60) ?? ""), text: entry.text, mode: .preview, dangerous: entry.dangerous)
        if let edited = editHistoryCommand?(initial) ?? (editHistoryCommand == nil ? editCommand(store: store, existing: initial) : nil) { _ = store.upsert(edited) }
    }
    @discardableResult
    private func deliver(_ text: String, execute: Bool, dangerous: Bool, plan: CommandDeliveryPlan, request: ScopeRequest?) -> Bool {
        guard NSApp.modalWindow == nil, plan.canSend else { reportMessage(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.a_target_is_authenticating_cannot_accept_input_or_is")); return false }
        guard validateText(text, execute: execute) else { return false }
        let ids = Set(plan.recipients.map(\.sessionID))
        let targets = members.filter { ids.contains($0.1.id) }.map(\.1)
        guard confirmDelivery(text, execute: execute, required: dangerous || plan.requiresConfirmation, dangerous: dangerous, targets: targets) else { return false }
        // Recheck every recipient even without a dialog. Dangerous-command confirmation
        // runs an event loop, so it must not bypass identity/generation/readiness checks.
        guard let current = makePlan(request), plan.canDeliver(comparedWith: current) else {
            reportMessage(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.a_session_reconnected_closed_became_busy_or_the_delivery")); refresh(); return false
        }
        var sent: [String] = []
        for recipient in plan.recipients {
            guard let session = targets.first(where: { $0.id == recipient.sessionID }),
                  session.sendCommand(text, execute: execute, expectedGeneration: recipient.generation, focusTerminal: false) else {
                reportMessage(L10n.text("workspace_command_controller.command_delivery_incomplete"), sent.isEmpty ? L10n.text("workspace_command_controller.no_commands_were_added_to_the_send_queue") : L10n.text("workspace_command_controller.queued_sending_stopped_before_the_remaining_targets_do_not", "\(sent.joined(separator: "、"))")); return false
            }
            sent.append(WorkspaceMenuRules.displayTitle(session.displayName))
        }
        return true
    }
    private func validateText(_ text: String, execute: Bool) -> Bool {
        do { try QuickCommand(name: L10n.text("common.send"), text: text, mode: execute ? .execute : .send).validate() }
        catch { reportMessage(L10n.text("common.command_not_sent"), error.localizedDescription); return false }
        return true
    }
    private func confirmDelivery(_ text: String, execute: Bool, required: Bool, dangerous: Bool, targets: [SSHSession]) -> Bool {
        if required {
            let title = dangerous ? L10n.plural("workspace_command_controller.send_a_dangerous_command_to_sessions", count: targets.count) : L10n.plural("workspace_command_controller.in_sessions", count: targets.count, "\(execute ? L10n.text("workspace_command_controller.execute") : L10n.text("common.send"))")
            let details = targets.map { WorkspaceMenuRules.displayTitle($0.displayName) + " · " + $0.endpointLabel }.joined(separator: "\n") +
                "\n\n" + String(text.prefix(1000)) + L10n.text("workspace_command_controller.n_nmultiple_sessions_on_the_same_host_will_each")
            guard approveDelivery?(title, details) ?? confirm(title, details, accept: execute ? L10n.text("workspace_command_controller.confirm_execute") : L10n.text("workspace_command_controller.confirm_send")) else { return false }
        }
        return true
    }
}
