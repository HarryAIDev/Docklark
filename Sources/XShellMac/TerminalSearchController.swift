import SessionCore
import AppKit
import SwiftTerm

/// A window-scoped search. Decorations never become a mouse selection or a remote command.
@MainActor
final class TerminalSearchController: NSWindowController, NSSearchFieldDelegate, NSWindowDelegate {
    private weak var workspace: SessionWindowController?
    let query = NSSearchField()
    let caseSensitive = NSButton(checkboxWithTitle: L10n.text("terminal_search_controller.match_case"), target: nil, action: nil)
    let regex = NSButton(checkboxWithTitle: L10n.text("terminal_search_controller.regular_expression"), target: nil, action: nil)
    let wrap = NSButton(checkboxWithTitle: L10n.text("terminal_search_controller.wrap_around"), target: nil, action: nil)
    let clearOnClose = NSButton(checkboxWithTitle: L10n.text("terminal_search_controller.clear_highlights_on_close"), target: nil, action: nil)
    let scope = NSPopUpButton(frame: .zero, pullsDown: false)
    private let result = label(L10n.text("terminal_search_controller.matches_are_highlighted_as_you_type_press_enter_or"), small: true)
    let matchColor = NSColorWell()
    let currentColor = NSColorWell()
    private let colors: SearchColorSettings
    private var cursor: (id: UUID, index: Int)?
    private var snapshots: [(session: SSHSession, snapshot: TerminalSearchSnapshot)] = []
    private var signature = ""
    private var debounce: Task<Void, Never>?
    private var snapshotTask: Task<TerminalSearchSnapshot?, Never>?
    private var active = false
    private var navigating = false
    private var requestID = UUID()
    var matchCount: Int { snapshots.reduce(0) { $0 + $1.snapshot.matches.count } }
    var currentMatch: (id: UUID, index: Int)? { cursor }
    init(workspace: SessionWindowController, colors: SearchColorSettings = .shared) {
        self.workspace = workspace; self.colors = colors
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 210),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = L10n.text("terminal_search_controller.find_docklark"); panel.isReleasedWhenClosed = false; panel.level = .normal
        panel.tabbingMode = .disallowed
        super.init(window: panel); panel.delegate = self
        query.placeholderString = L10n.text("terminal_search_controller.find_text"); query.delegate = self
        // NSSearchField otherwise sends its action after a typing delay as well as Return.
        // Text-change notifications update decorations; only an explicit submission navigates.
        query.sendsWholeSearchString = true; query.sendsSearchStringImmediately = false
        query.target = self; query.action = #selector(nextAction)
        scope.addItems(withTitles: [L10n.text("terminal_search_controller.current_tab"), L10n.text("terminal_search_controller.all_tabs_in_this_window")])
        scope.target = self; scope.action = #selector(optionsChanged)
        wrap.state = .on; clearOnClose.state = .on
        for button in [caseSensitive, regex] { button.target = self; button.action = #selector(optionsChanged) }
        let buttons = NSStackView(views: [caseSensitive, regex, wrap]); buttons.spacing = 12
        let previous = ActionButton(L10n.text("terminal_search_controller.previous_match")) { [weak self] in Task { await self?.find(backward: true) } }
        let next = ActionButton(L10n.text("terminal_search_controller.next_match")) { [weak self] in Task { await self?.find(backward: false) } }
        let close = ActionButton(L10n.text("common.close")) { [weak self] in self?.window?.performClose(nil) }
        let controls = NSStackView(views: [scope, previous, next, close]); controls.spacing = 10
        for well in [matchColor, currentColor] {
            well.widthAnchor.constraint(equalToConstant: 48).isActive = true
            well.heightAnchor.constraint(equalToConstant: 24).isActive = true
            well.target = self; well.action = #selector(colorEdited(_:))
        }
        let reset = ActionButton(L10n.text("common.restore_defaults")) { [weak self] in self?.colors.restoreDefaults() }
        let palette = NSStackView(views: [label(L10n.text("terminal_search_controller.all_matches")), matchColor, label(L10n.text("terminal_search_controller.current_match")), currentColor, reset]); palette.spacing = 8
        let stack = NSStackView(views: [query, buttons, controls, palette, clearOnClose, result])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        query.widthAnchor.constraint(equalToConstant: 620).isActive = true
        pin(stack, to: panel.contentView!, inset: 12)
        NotificationCenter.default.addObserver(self, selector: #selector(colorsChanged), name: SearchColorSettings.changed, object: colors)
        colorsChanged(); panel.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }
    func present(prefill: String?) {
        if let prefill, !prefill.isEmpty, !prefill.contains("\n"), prefill.utf8.count <= 512 { query.stringValue = prefill }
        active = true; showWindow(nil); window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(query)
        schedule()
    }
    @objc private func colorEdited(_ sender: NSColorWell) { colors.set(sender.color, current: sender === currentColor) }
    @objc private func colorsChanged() {
        matchColor.color = SearchColorSettings.color(colors.matchRGB); currentColor.color = SearchColorSettings.color(colors.currentRGB)
        if active { schedule() } else { paint() }
    }
    @objc private func nextAction() {
        // Search-cell completion/accessibility actions are not navigation requests.
        guard let event = NSApp.currentEvent, event.type == .keyDown,
              event.keyCode == 36 || event.keyCode == 76 else { return }
        Task { await find(backward: event.modifierFlags.contains(.shift)) }
    }
    @objc private func optionsChanged() { inputChanged() }
    func controlTextDidChange(_ notification: Notification) { inputChanged() }
    private func inputChanged() {
        snapshotTask?.cancel(); snapshotTask = nil; requestID = UUID()
        active = true; clearHighlights(); cursor = nil; signature = ""; schedule()
    }
    private func clearHighlights() {
        snapshots.forEach { $0.session.terminal.clearSearchHighlights() }; snapshots = []
    }
    func sessionWillLeave(_ id: UUID) {
        snapshotTask?.cancel(); snapshotTask = nil; requestID = UUID()
        snapshots.removeAll { $0.session.id == id }
        if cursor?.id == id { cursor = nil }
        signature = ""
    }
    func workspaceChanged() { if active && !navigating { schedule() } }
    // Live decoration updates happen in the render transaction. This timer only
    // refreshes the result count/navigation model and reuses unchanged snapshots.
    func outputChanged() { if active { schedule(restart: false) } }
    private func schedule(restart: Bool = true) {
        if !restart && debounce != nil { return } // Continuous output must not starve refreshes.
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self else { return }; self.debounce = nil; await self.refreshMatches()
        }
    }
    /// Shared by incremental highlighting and navigation; deliberately does not reveal a result.
    @discardableResult
    func refreshMatches() async -> Bool {
        guard let workspace else { return false }
        snapshotTask?.cancel(); snapshotTask = nil
        active = true
        let ticket = UUID(); requestID = ticket
        let text = query.stringValue
        func reject(_ reason: String) -> Bool {
            clearHighlights(); cursor = nil; signature = ""; result.stringValue = reason; return false
        }
        guard !text.isEmpty else { return reject(L10n.text("terminal_search_controller.enter_text_to_find")) }
        guard text.utf8.count <= 512 else { return reject(L10n.text("terminal_search_controller.search_text_cannot_exceed_512_bytes")) }
        let options = SearchOptions(caseSensitive: caseSensitive.state == .on, regex: regex.state == .on)
        let candidates = scope.indexOfSelectedItem == 0 ? workspace.selected.map { [$0] } ?? [] : workspace.sessions
        let newSignature = "\(text)|\(options.caseSensitive)|\(options.regex)|\(scope.indexOfSelectedItem)|\(candidates.map(\.id))"
        var next: [(session: SSHSession, snapshot: TerminalSearchSnapshot)] = []
        for session in candidates {
            let task = Task { await session.terminal.searchSnapshotAsync(text, options: options) }
            snapshotTask = task
            let captured = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            if requestID == ticket { snapshotTask = nil }
            guard let snapshot = captured,
                  !Task.isCancelled, requestID == ticket, active else { return false }
            if let error = snapshot.error { return reject(L10n.text("terminal_search_controller.invalid_regular_expression", error)) }
            next.append((session, snapshot))
        }
        guard query.stringValue == text, requestID == ticket else { return false }
        if newSignature != signature { cursor = nil }
        else if let cursor {
            if let old = snapshots.first(where: { $0.session.id == cursor.id })?.snapshot,
               old.matches.indices.contains(cursor.index),
               let updated = next.first(where: { $0.session.id == cursor.id })?.snapshot,
               let index = updated.index(of: old.matches[cursor.index]) {
                self.cursor = (cursor.id, index)
            } else { self.cursor = nil }
        }
        let ids = Set(candidates.map(\.id))
        snapshots.filter { !ids.contains($0.session.id) }.forEach { $0.session.terminal.clearSearchHighlights() }
        snapshots = next; signature = newSignature; paint()
        updateResult(); return matchCount > 0
    }
    private func paint() {
        for (session, snapshot) in snapshots {
            session.terminal.setSearchHighlights(snapshot, current: cursor?.id == session.id ? cursor?.index : nil, palette: colors.palette)
        }
    }
    private func updateResult() {
        if snapshots.contains(where: { $0.snapshot.limited }) {
            result.stringValue = L10n.text("terminal_improvements.search_limited", String(matchCount)); return
        }
        guard matchCount > 0 else { result.stringValue = L10n.text("terminal_search_controller.no_matches_found"); return }
        if let cursor, let position = snapshots.firstIndex(where: { $0.session.id == cursor.id }) {
            let count = snapshots.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count }
            result.stringValue = "\(count + cursor.index + 1) / \(matchCount) · \(snapshots[position].session.displayName)"
        } else { result.stringValue = L10n.plural("terminal_search_controller.matches_press_enter_or_use_the_arrow_buttons_to", count: matchCount) }
    }
    @discardableResult
    func find(backward: Bool) async -> Bool {
        debounce?.cancel(); debounce = nil
        guard await refreshMatches(), let workspace else { return false }
        let matches = snapshots.filter { !$0.snapshot.matches.isEmpty }
        var flat: Int
        if let cursor, let position = matches.firstIndex(where: { $0.session.id == cursor.id }) {
            flat = matches.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count } + cursor.index + (backward ? -1 : 1)
        } else {
            let position = matches.firstIndex(where: { $0.session.id == workspace.selected?.id }) ?? (backward ? matches.count - 1 : 0)
            flat = matches.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count } + (backward ? matches[position].snapshot.matches.count - 1 : 0)
        }
        if flat < 0 || flat >= matchCount {
            guard wrap.state == .on else { result.stringValue = L10n.text("terminal_search_controller.reached_the_wrap_around_is_disabled", "\(backward ? L10n.text("terminal_search_controller.beginning") : L10n.text("terminal_search_controller.end"))"); return false }
            flat = (flat + matchCount) % matchCount
        }
        var remaining = flat
        for (session, snapshot) in matches {
            if remaining >= snapshot.matches.count { remaining -= snapshot.matches.count; continue }
            navigating = true; workspace.activateSearchResult(session.id); navigating = false
            // Activation can resize a hidden terminal. Recompute before navigating if necessary.
            if !session.terminal.revealSearchMatch(snapshot, index: remaining) {
                // Showing an inactive split/tab commits its actual grid size.
                // Re-search the now-visible text rather than requiring another Return.
                guard let updated = await session.terminal.searchSnapshotAsync(query.stringValue,
                        options: SearchOptions(caseSensitive: caseSensitive.state == .on, regex: regex.state == .on)),
                      !Task.isCancelled, !updated.matches.isEmpty,
                      let index = snapshots.firstIndex(where: { $0.session.id == session.id }) else {
                    cursor = nil; schedule(); return false
                }
                remaining = min(remaining, updated.matches.count - 1)
                snapshots[index].snapshot = updated
                guard session.terminal.revealSearchMatch(updated, index: remaining) else { schedule(); return false }
            }
            cursor = (session.id, remaining); paint(); updateResult(); return true
        }
        return false
    }
    func windowWillClose(_ notification: Notification) {
        snapshotTask?.cancel(); snapshotTask = nil
        requestID = UUID(); debounce?.cancel(); debounce = nil; matchColor.deactivate(); currentColor.deactivate()
        if clearOnClose.state == .on { active = false; cursor = nil; clearHighlights() }
        if let workspace, let selected = workspace.selected { workspace.window?.makeFirstResponder(selected.terminal) }
    }
}
