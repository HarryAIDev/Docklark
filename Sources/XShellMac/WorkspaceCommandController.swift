import AppKit
import SessionCore

/// Exactly one composer per workspace window, outside every split controller.
@MainActor
final class WorkspaceCommandController: NSObject {
    static let recipientsChanged = Notification.Name("Docklark.CommandRecipientsChanged")
    weak var workspace: SessionWindowController?
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 72))
    let composer = CommandComposerView(frame: NSRect(x: 0, y: 0, width: 900, height: 22))
    let scopePicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let targetButton = NSButton(title: L10n.text("workspace_command_controller.select_targets"), target: nil, action: nil)
    private let groups = NSPopUpButton(frame: .zero, pullsDown: false)
    private let quickBar = HorizontalBar(height: 30, overlayScrolling: true)
    private let sendButton = NSButton(title: L10n.text("common.send"), target: nil, action: nil)
    private(set) var scope: CommandSendScope = .activeSession
    private(set) var selectedSessionIDs = Set<UUID>()
    private var lastPlan: CommandDeliveryPlan?
    private var stagedPlan: CommandDeliveryPlan?
    private var stagedDanger = false
    var workspaceProvider: () -> [SessionWindowController] = { SessionMoveCoordinator.shared.registeredWorkspaces }
    // Test injection avoids dismissing a real modal dialog from a test runner.
    var approveDelivery: ((String, String) -> Bool)?

    init(workspace: SessionWindowController) {
        self.workspace = workspace
        super.init()
        buildInterface(); reloadCatalog(); refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(recipientsDidChange),
                                               name: Self.recipientsChanged, object: nil)
    }
    func stop() { NotificationCenter.default.removeObserver(self) }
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
        groups.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 132 : 112).isActive = true
        let manage = ActionButton(L10n.text("workspace_command_controller.manage_commands")) { [weak self] in self?.workspace?.onManageCommands?() }
        quickBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let tools = NSStackView(views: [groups, quickBar, manage])
        tools.identifier = NSUserInterfaceItemIdentifier("Docklark.QuickCommandRow")
        tools.spacing = 6; tools.orientation = .horizontal; tools.alignment = .centerY; tools.distribution = .fill
        composer.minSize = .zero; composer.isRichText = false
        composer.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        composer.isAutomaticQuoteSubstitutionEnabled = false; composer.isAutomaticDashSubstitutionEnabled = false
        composer.isVerticallyResizable = true; composer.isHorizontallyResizable = false; composer.autoresizingMask = [.width]
        composer.textContainerInset = NSSize(width: 4, height: 3)
        composer.textContainer?.widthTracksTextView = true; composer.textContainer?.heightTracksTextView = false
        composer.textContainer?.containerSize.height = CGFloat.greatestFiniteMagnitude
        composer.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        composer.onSubmit = { [weak self] in self?.sendComposer() }
        composer.toolTip = L10n.text("workspace_command_controller.enter_sends_and_executes_shift_enter_inserts_a_newline")
        let scroll = NSScrollView(); scroll.documentView = composer; scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        scroll.heightAnchor.constraint(equalToConstant: 26).isActive = true
        sendButton.bezelStyle = .rounded; sendButton.target = self; sendButton.action = #selector(submit)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        scroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopePicker.setContentCompressionResistancePriority(.required, for: .horizontal)
        let input = NSStackView(views: [scopePicker, targetButton, scroll, sendButton])
        input.identifier = NSUserInterfaceItemIdentifier("Docklark.ComposerInputRow")
        input.orientation = .horizontal; input.alignment = .centerY; input.distribution = .fill
        input.detachesHiddenViews = true; input.spacing = 6
        let root = NSStackView(views: [tools, input]); root.orientation = .vertical; root.alignment = .leading
        root.spacing = 4; root.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        for row in [tools, input] { row.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -16).isActive = true }
        pin(root, to: view)
        view.heightAnchor.constraint(equalToConstant: 72).isActive = true
    }

    private var workspaces: [SessionWindowController] {
        var values = workspaceProvider()
        if let workspace, !values.contains(where: { $0 === workspace }) { values.append(workspace) }
        return values.filter(\.acceptsCommandRouting).sorted { $0.workspaceID.uuidString < $1.workspaceID.uuidString }
    }
    private var members: [(SessionWindowController, SSHSession)] {
        workspaces.flatMap { window in window.sessions.map { (window, $0) } }
    }
    func currentPlan() -> CommandDeliveryPlan? {
        guard let workspace, workspace.acceptsCommandRouting else { return nil }
        let candidates = members.map { window, session in
            CommandRecipient(sessionID: session.id, windowID: window.workspaceID, generation: session.inputGeneration,
                             isRemote: session.state.isRemote || session.state == .switching,
                             canSend: window.window?.attachedSheet == nil && session.canSendCommands)
        }
        return CommandDeliveryPlan(scope: scope, windowID: workspace.workspaceID, activeSession: workspace.selected?.id,
                                   selected: selectedSessionIDs, candidates: candidates)
    }
    private func clearDraft() {
        composer.string = ""; stagedDanger = false; stagedPlan = nil
    }
    func setScope(_ value: CommandSendScope) {
        scope = value; scopePicker.selectItem(at: value.rawValue); refresh()
    }
    func setSelectedSessions(_ ids: Set<UUID>) { selectedSessionIDs = ids; refresh() }
    @objc private func scopeChanged() {
        guard let value = CommandSendScope(rawValue: scopePicker.indexOfSelectedItem) else { return }
        setScope(value)
    }
    func refresh() {
        let plan = currentPlan()
        if let lastPlan {
            if plan.map({ !lastPlan.hasSameTargets(as: $0) }) ?? true { clearDraft() }
        }
        lastPlan = plan
        targetButton.isHidden = scope != .selectedSessions
        targetButton.isEnabled = scope == .selectedSessions
        targetButton.title = selectedSessionIDs.isEmpty ? L10n.text("workspace_command_controller.select_targets") : L10n.text("workspace_command_controller.selected", "\(selectedSessionIDs.count)")
        let count = plan?.recipients.count ?? 0
        sendButton.title = count > 1 ? L10n.text("workspace_command_controller.send_to", "\(count)") : L10n.text("common.send")
        sendButton.isEnabled = plan?.canSend == true
        // A draft may be composed while temporarily busy, but never sent into authentication.
        composer.isEditable = workspace?.acceptsCommandRouting == true
        let ids = Set(plan?.recipients.map(\.sessionID) ?? [])
        let details = members.filter { ids.contains($0.1.id) }.map { window, session in
            "\(WorkspaceMenuRules.displayTitle(window.window?.title ?? L10n.text("common.workspace_windows"))) / \(WorkspaceMenuRules.displayTitle(session.displayName)) · \(session.endpointLabel)"
        }.joined(separator: "\n")
        scopePicker.toolTip = scope.title + L10n.plural("workspace_command_controller.targets_n", count: count) + details +
            L10n.text("workspace_command_controller.nwindow_wide_scopes_include_ssh_sessions_only_excluding_local")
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
        let old = groups.titleOfSelectedItem
        let values = [L10n.text("workspace_command_controller.all_commands")] + Array(Set(workspace?.store.value.commands.map(\.group) ?? [])).sorted()
        groups.removeAllItems(); groups.addItems(withTitles: values)
        if let old, values.contains(old) { groups.selectItem(withTitle: old) }
        renderCommands()
    }
    @objc private func groupChanged() { renderCommands() }
    private func renderCommands() {
        let group = groups.indexOfSelectedItem == 0 ? nil : groups.titleOfSelectedItem
        let commands = (workspace?.store.value.commands ?? []).filter { group == nil || $0.group == group }
        let buttons: [NSView] = commands.map { command in
            let button = ActionButton((command.dangerous ? "⚠ " : "") + command.name) { [weak self] in self?.useCommand(command) }
            button.toolTip = "\(command.group) · \(command.mode.title)\n\(command.text)"; return button
        }
        quickBar.replace(buttons.isEmpty ? [label(L10n.text("workspace_command_controller.add_quick_commands_in_manage_commands"), small: true)] : buttons)
    }
    func useCommand(_ command: QuickCommand) {
        guard let plan = currentPlan(), plan.canSend else { message(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.select_a_target_session_that_can_accept_input_first")); return }
        if command.mode == .preview {
            composer.string = command.text; stagedPlan = plan; stagedDanger = command.dangerous
            workspace?.window?.makeFirstResponder(composer)
        } else { _ = deliver(command.text, execute: command.mode == .execute, dangerous: command.dangerous, plan: plan) }
    }
    @objc private func submit() { sendComposer() }
    func sendComposer() {
        guard !composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let plan = currentPlan(), let previous = stagedPlan ?? lastPlan, previous.hasSameTargets(as: plan) else {
            message(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.the_delivery_scope_or_connection_changed_confirm_your_targets")); refresh(); return
        }
        if deliver(composer.string, execute: true, dangerous: stagedDanger, plan: plan) {
            clearDraft(); composer.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
    }
    @discardableResult
    private func deliver(_ text: String, execute: Bool, dangerous: Bool, plan: CommandDeliveryPlan) -> Bool {
        guard NSApp.modalWindow == nil, plan.canSend else { message(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.a_target_is_authenticating_cannot_accept_input_or_is")); return false }
        do { try QuickCommand(name: L10n.text("common.send"), text: text, mode: execute ? .execute : .send).validate() }
        catch { message(L10n.text("common.command_not_sent"), error.localizedDescription); return false }
        let ids = Set(plan.recipients.map(\.sessionID))
        let targets = members.filter { ids.contains($0.1.id) }.map(\.1)
        if dangerous || plan.requiresConfirmation {
            let title = dangerous ? L10n.plural("workspace_command_controller.send_a_dangerous_command_to_sessions", count: targets.count) : L10n.plural("workspace_command_controller.in_sessions", count: targets.count, "\(execute ? L10n.text("workspace_command_controller.execute") : L10n.text("common.send"))")
            let details = targets.map { WorkspaceMenuRules.displayTitle($0.displayName) + " · " + $0.endpointLabel }.joined(separator: "\n") +
                "\n\n" + String(text.prefix(1000)) + L10n.text("workspace_command_controller.n_nmultiple_sessions_on_the_same_host_will_each")
            guard approveDelivery?(title, details) ?? confirm(title, details, accept: execute ? L10n.text("workspace_command_controller.confirm_execute") : L10n.text("workspace_command_controller.confirm_send")) else { return false }
        }
        // Recheck every recipient even without a dialog. Dangerous-command confirmation
        // runs an event loop, so it must not bypass identity/generation/readiness checks.
        guard let current = currentPlan(), plan.canDeliver(comparedWith: current) else {
            message(L10n.text("common.command_not_sent"), L10n.text("workspace_command_controller.a_session_reconnected_closed_became_busy_or_the_delivery")); refresh(); return false
        }
        var sent: [String] = []
        for recipient in plan.recipients {
            guard let session = targets.first(where: { $0.id == recipient.sessionID }),
                  session.sendCommand(text, execute: execute, expectedGeneration: recipient.generation, focusTerminal: false) else {
                message(L10n.text("workspace_command_controller.command_delivery_incomplete"), sent.isEmpty ? L10n.text("workspace_command_controller.no_commands_were_added_to_the_send_queue") : L10n.text("workspace_command_controller.queued_sending_stopped_before_the_remaining_targets_do_not", "\(sent.joined(separator: "、"))")); return false
            }
            sent.append(WorkspaceMenuRules.displayTitle(session.displayName))
        }
        return true
    }
}
