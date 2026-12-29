import SessionCore
import AppKit
import SwiftTerm

/// A window-scoped search. Decorations never become a mouse selection or a remote command.
@MainActor
final class TerminalSearchController: NSWindowController, NSSearchFieldDelegate, NSWindowDelegate {
    private weak var workspace: SessionWindowController?
    let fields = TerminalSearchFields(frame: .zero)
    private var selectedEntry = TerminalSearchEntry(slot: 0)
    var query: NSSearchField { selectedEntry.field }
    private lazy var detachedHeight = detachedQueryHost.heightAnchor.constraint(equalToConstant: 28)
    let inlineBar = TerminalSearchBarView(frame: .zero)
    private let detachedQueryHost = NSView()
    private weak var inlineHost: TerminalSearchOverlayView?
    private(set) var presentation: TerminalSearchPresentation = .hidden
    let caseSensitive = NSButton(checkboxWithTitle: L10n.text("terminal_search_controller.match_case"), target: nil, action: nil)
    let regex = NSButton(checkboxWithTitle: L10n.text("terminal_search_controller.regular_expression"), target: nil, action: nil)
    let wrap = NSButton(checkboxWithTitle: L10n.text("terminal_search_controller.wrap_around"), target: nil, action: nil)
    let clearOnClose = NSButton(checkboxWithTitle: L10n.text("terminal_search_controller.clear_highlights_on_close"), target: nil, action: nil)
    let scope = NSPopUpButton(frame: .zero, pullsDown: false)
    private let result = label(L10n.text("terminal_search_controller.matches_are_highlighted_as_you_type_press_enter_or"), small: true)
    let matchColor = NSColorWell()
    let currentColor = NSColorWell()
    private let colors: SearchColorSettings
    private var paintedSessions: [UUID: SSHSession] = [:]
    private var cursor: (id: UUID, index: Int)? {
        get { selectedEntry.cursor }
        set { selectedEntry.cursor = newValue }
    }
    private var debounce: Task<Void, Never>?
    private var snapshotTask: Task<TerminalSearchSnapshot?, Never>?
    private var navigationTask: Task<Void, Never>?
    private var active = false
    private var navigating = false
    private var stopped = false
    private var lastSubmission: (code: UInt16, timestamp: TimeInterval, modifiers: NSEvent.ModifierFlags)?
    private var requestID = UUID()
    var matchCount: Int { selectedEntry.matchCount }
    var currentMatch: (id: UUID, index: Int)? { cursor }
    init(workspace: SessionWindowController, colors: SearchColorSettings = .shared) {
        self.workspace = workspace; self.colors = colors
        let panel = TerminalSearchWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 210),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = L10n.text("terminal_search_controller.find_docklark"); panel.isReleasedWhenClosed = false; panel.level = .normal
        panel.tabbingMode = .disallowed
        super.init(window: panel); panel.delegate = self; panel.searchController = self
        install(selectedEntry)
        fields.add.handler = { [weak self] in self?.addKeyword() }
        scope.addItems(withTitles: [L10n.text("terminal_search_controller.current_tab"), L10n.text("terminal_search_controller.all_tabs_in_this_window")])
        scope.target = self; scope.action = #selector(optionsChanged)
        wrap.state = .on; clearOnClose.state = .on
        for button in [caseSensitive, regex] { button.target = self; button.action = #selector(optionsChanged) }
        let buttons = NSStackView(views: [caseSensitive, regex, wrap]); buttons.spacing = 12
        let previous = ActionButton(L10n.text("terminal_search_controller.previous_match")) { [weak self] in self?.navigate(backward: true) }
        let next = ActionButton(L10n.text("terminal_search_controller.next_match")) { [weak self] in self?.navigate(backward: false) }
        let dock = ActionButton(L10n.text("terminal_search_controller.dock")) { [weak self] in self?.present(prefill: nil, presentation: .inline) }
        dock.identifier = NSUserInterfaceItemIdentifier("Docklark.Search.Dock")
        let close = ActionButton(L10n.text("common.close")) { [weak self] in self?.dismiss() }
        let controls = NSStackView(views: [scope, previous, next, dock, close]); controls.spacing = 8
        for well in [matchColor, currentColor] {
            well.widthAnchor.constraint(equalToConstant: 48).isActive = true
            well.heightAnchor.constraint(equalToConstant: 24).isActive = true
            well.target = self; well.action = #selector(colorEdited(_:))
        }
        let reset = ActionButton(L10n.text("common.restore_defaults")) { [weak self] in
            guard let self else { return }
            self.colors.restoreDefaults(slot: self.selectedEntry.slot)
        }
        let palette = NSStackView(views: [label(L10n.text("terminal_search_controller.all_matches")), matchColor, label(L10n.text("terminal_search_controller.current_match")), currentColor, reset]); palette.spacing = 8
        let stack = NSStackView(views: [detachedQueryHost, buttons, controls, palette, clearOnClose, result])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        detachedQueryHost.widthAnchor.constraint(equalToConstant: 620).isActive = true
        detachedHeight.isActive = true
        pin(fields, to: detachedQueryHost)
        pin(stack, to: panel.contentView!, inset: 12)
        inlineBar.previous.handler = { [weak self] in self?.navigate(backward: true) }
        inlineBar.next.handler = { [weak self] in self?.navigate(backward: false) }
        inlineBar.expand.handler = { [weak self] in self?.present(prefill: nil, presentation: .detached) }
        inlineBar.close.handler = { [weak self] in self?.dismiss() }
        inlineBar.updateScope(allTabs: false)
        NotificationCenter.default.addObserver(self, selector: #selector(colorsChanged), name: SearchColorSettings.changed, object: colors)
        colorsChanged(); panel.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }
    private func install(_ entry: TerminalSearchEntry) {
        entry.field.delegate = self; entry.field.target = self; entry.field.action = #selector(nextAction)
        entry.field.onFocus = { [weak self, weak entry] in
            if let entry { self?.select(entry) }
        }
        entry.swatch.target = self; entry.swatch.action = #selector(colorEdited(_:))
        entry.remove.handler = { [weak self, weak entry] in
            if let entry { self?.removeKeyword(entry) }
        }
        fields.append(entry)
    }
    private func select(_ entry: TerminalSearchEntry) {
        guard selectedEntry !== entry, fields.entries.contains(where: { $0 === entry }) else { return }
        navigationTask?.cancel()
        deactivateWells()
        selectedEntry = entry
        colorsChanged(); showSelectedStatus()
    }
    private func addKeyword() {
        guard !stopped, let slot = (0..<SearchColorSettings.slotCount).first(where: { index in
            !fields.entries.contains { $0.slot == index }
        }) else { return }
        cancelRequests()
        let entry = TerminalSearchEntry(slot: slot)
        entry.reset()
        install(entry); select(entry)
        updateFieldLayout()
    }
    private func removeKeyword(_ entry: TerminalSearchEntry) {
        guard !stopped, fields.entries.count > 1, let index = fields.entries.firstIndex(where: { $0 === entry }) else { return }
        cancelRequests()
        if entry === selectedEntry { entry.field.window?.makeFirstResponder(nil) }
        fields.remove(entry)
        if entry === selectedEntry { select(fields.entries[min(index, fields.entries.count - 1)]) }
        updateFieldLayout()
    }
    private func updateFieldLayout() {
        let extra = fields.extraHeight
        inlineBar.extraHeight = extra
        detachedHeight.constant = 28 + extra
        if let window {
            var frame = window.frame
            let height = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 650, height: 210 + extra)).height
            frame.origin.y = frame.maxY - height; frame.size.height = height
            window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
        }
        inlineHost?.layoutSubtreeIfNeeded()
        fields.window?.makeFirstResponder(query)
        paint(); schedule()
    }
    private func deactivateWells() {
        matchColor.deactivate(); currentColor.deactivate()
        fields.entries.forEach { $0.swatch.deactivate() }
    }
    func present(prefill: String?, presentation mode: TerminalSearchPresentation = .detached) {
        guard !stopped else { return }
        guard mode != .hidden else { dismiss(); return }
        if presentation == .hidden { useSelection(prefill) }
        // AppKit may focus the first field automatically when ordering a window in.
        let field = query
        let selection = query.currentEditor()?.selectedRange
        if presentation != mode {
            query.window?.makeFirstResponder(nil)
            fields.removeFromSuperview(); inlineHost?.removeBar(); inlineHost = nil
            deactivateWells()
            // orderOut is a presentation change, not a close/highlight reset.
            window?.orderOut(nil); presentation = mode
            pin(fields, to: mode == .inline ? inlineBar.queryHost : detachedQueryHost)
        }
        active = true
        if mode == .inline {
            attachInlineBar()
            if inlineHost != nil { workspace?.window?.makeKeyAndOrderFront(nil); workspace?.window?.makeFirstResponder(field) }
        } else {
            window?.initialFirstResponder = field
            showWindow(nil); window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(field)
        }
        if let selection, NSMaxRange(selection) <= (query.stringValue as NSString).length { query.currentEditor()?.selectedRange = selection }
        schedule()
    }
    func useSelection(_ text: String?) {
        guard let text, !text.isEmpty, !text.contains("\n"), !text.contains("\r"), text.utf8.count <= 512 else { return }
        if query.stringValue != text { query.stringValue = text; inputChanged() }
    }
    private func attachInlineBar() {
        guard presentation == .inline, let workspace else { return }
        let host = workspace.selected == nil ? nil : workspace.panes[workspace.layout.activePane]?.searchOverlay
        guard inlineHost !== host else { return }
        let focused = ownsQueryFocus(in: query.window)
        let selection = query.currentEditor()?.selectedRange
        if focused { query.window?.makeFirstResponder(nil) }
        inlineHost?.removeBar(); inlineHost = host; host?.install(inlineBar)
        if focused, let host {
            host.window?.makeFirstResponder(query)
            if let selection { query.currentEditor()?.selectedRange = selection }
        }
    }
    private func ownsQueryFocus(in window: NSWindow?) -> Bool {
        guard let window else { return false }
        if window.firstResponder === query { return true }
        return (window.firstResponder as? NSTextView)?.delegate as AnyObject? === query
    }
    func routeShortcut(_ event: NSEvent, in source: NSWindow) -> Bool {
        guard !stopped, event.type == .keyDown, source.attachedSheet == nil, NSApp.modalWindow == nil,
              RunLoop.current.currentMode != .eventTracking,
              source === window || (presentation == .inline && ownsQueryFocus(in: source)) else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if ownsQueryFocus(in: source), (source.firstResponder as? NSTextView)?.hasMarkedText() != true {
            // NSSearchField's deferred action can arrive without the original key
            // event. Route explicit keys before AppKit consumes them; never consume
            // IME confirmation/cancellation or ordinary terminal Return/Escape.
            if (event.keyCode == 36 || event.keyCode == 76), flags.isEmpty || flags == .shift {
                submit(event); return true
            }
            if event.keyCode == 53, flags.isEmpty { dismiss(); return true }
        }
        guard let mode = TerminalSearchPresentation.shortcut(event) else { return false }
        if !event.isARepeat { present(prefill: nil, presentation: mode) }
        return true
    }
    func navigate(backward: Bool) {
        guard !stopped else { return }
        navigationTask?.cancel()
        navigationTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.find(backward: backward)
        }
    }
    @objc private func colorEdited(_ sender: NSColorWell) {
        let entry = fields.entries.first { $0.swatch === sender } ?? selectedEntry
        colors.set(sender.color, current: sender === currentColor, slot: entry.slot)
    }
    @objc private func colorsChanged() {
        for entry in fields.entries {
            let palette = colors.palette(for: entry.slot)
            entry.swatch.color = SearchColorSettings.color(palette.matchBackground)
            if entry === selectedEntry {
                matchColor.color = entry.swatch.color
                currentColor.color = SearchColorSettings.color(palette.currentBackground)
            }
        }
        paint()
    }
    @objc private func nextAction() {
        // Search-cell completion/accessibility actions are not navigation requests.
        guard let event = NSApp.currentEvent, event.type == .keyDown,
              event.keyCode == 36 || event.keyCode == 76 else { return }
        submit(event)
    }
    private func submit(_ event: NSEvent?) {
        guard (query.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        // Input-method/accessibility delegate calls can leave a mouse event as currentEvent.
        let keyEvent = event.flatMap { $0.type == .keyDown ? $0 : nil }
        if let event = keyEvent {
            // eventNumber is only valid for mouse events and raises an AppKit
            // exception for key events. Use the keyboard event's own identity.
            if lastSubmission?.code == event.keyCode, lastSubmission?.timestamp == event.timestamp,
               lastSubmission?.modifiers == event.modifierFlags { return }
            lastSubmission = (event.keyCode, event.timestamp, event.modifierFlags)
        }
        navigate(backward: keyEvent?.modifierFlags.contains(.shift) == true)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === query, !textView.hasMarkedText() else { return false }
        if selector == #selector(NSResponder.cancelOperation(_:)) { dismiss(); return true }
        if selector == #selector(NSResponder.insertNewline(_:)) { submit(NSApp.currentEvent); return true }
        return false
    }
    @objc private func optionsChanged() { inputChanged(all: true) }
    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSSearchField,
           let entry = fields.entries.first(where: { $0.field === field }) { select(entry) }
        inputChanged()
    }
    private func inputChanged(all: Bool = false) {
        guard !stopped else { return }
        cancelRequests()
        inlineBar.updateScope(allTabs: scope.indexOfSelectedItem == 1)
        active = true
        for entry in fields.entries where all || entry === selectedEntry { entry.reset() }
        paint(); showSelectedStatus(); schedule()
    }
    private func cancelRequests() {
        snapshotTask?.cancel(); snapshotTask = nil; requestID = UUID()
        debounce?.cancel(); debounce = nil; navigationTask?.cancel(); navigationTask = nil
    }
    private func clearHighlights() {
        for session in paintedSessions.values { session.terminal.clearSearchHighlights() }
        paintedSessions.removeAll()
        fields.entries.forEach { $0.reset() }
    }
    func sessionWillLeave(_ id: UUID) {
        cancelRequests()
        paintedSessions.removeValue(forKey: id)?.terminal.clearSearchHighlights()
        for entry in fields.entries {
            entry.snapshots.removeAll { $0.session.id == id }
            if entry.cursor?.id == id { entry.cursor = nil }
            entry.signature = ""
        }
    }
    func workspaceChanged() {
        attachInlineBar()
        if active && !navigating { cancelRequests(); schedule() }
    }
    // Live decoration updates happen in the render transaction. This timer only
    // refreshes the result count/navigation model and reuses unchanged snapshots.
    func outputChanged() { if active { schedule(restart: false) } }
    private func schedule(restart: Bool = true) {
        guard !stopped else { return }
        if !restart && debounce != nil { return } // Continuous output must not starve refreshes.
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self else { return }
            self.debounce = nil
            // Coalesce ongoing output without repeatedly cancelling a slow multi-tab scan.
            if self.snapshotTask != nil { self.schedule(restart: false); return }
            await self.refreshMatches()
        }
    }
    /// Refresh every field without moving the viewport. Errors are local to one keyword.
    @discardableResult
    func refreshMatches() async -> Bool {
        guard !stopped, !Task.isCancelled, let workspace,
              (query.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return false }
        snapshotTask?.cancel(); snapshotTask = nil
        active = true
        let ticket = UUID(); requestID = ticket
        let allTabs = scope.indexOfSelectedItem == 1
        inlineBar.updateScope(allTabs: allTabs)
        let options = SearchOptions(caseSensitive: caseSensitive.state == .on, regex: regex.state == .on)
        let candidates = allTabs ? workspace.sessions : workspace.selected.map { [$0] } ?? []
        keywords: for entry in fields.entries {
            let text = entry.field.stringValue
            guard !text.isEmpty else { entry.reset(); continue }
            guard text.utf8.count <= 512 else {
                entry.reset()
                entry.setStatus(L10n.text("terminal_search_controller.search_text_cannot_exceed_512_bytes"),
                                compact: L10n.text("terminal_search_controller.too_long"), error: true)
                continue
            }
            let signature = "\(text)|\(options.caseSensitive)|\(options.regex)|\(allTabs)|\(candidates.map(\.id))"
            var next: [TerminalSearchEntry.Result] = []
            for session in candidates {
                let task = Task { await session.terminal.searchSnapshotAsync(text, options: options, slot: entry.slot) }
                snapshotTask = task
                let captured = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                if requestID == ticket { snapshotTask = nil }
                guard let snapshot = captured, !Task.isCancelled, requestID == ticket, active,
                      entry.field.stringValue == text else { return false }
                if let error = snapshot.error {
                    entry.reset()
                    entry.setStatus(L10n.text("terminal_search_controller.invalid_regular_expression", error),
                                    compact: L10n.text("terminal_search_controller.regex_error"), error: true)
                    continue keywords
                }
                next.append((session, snapshot))
            }
            if signature != entry.signature { entry.cursor = nil }
            else if let cursor = entry.cursor {
                if let old = entry.snapshots.first(where: { $0.session.id == cursor.id })?.snapshot,
                   old.matches.indices.contains(cursor.index),
                   let updated = next.first(where: { $0.session.id == cursor.id })?.snapshot,
                   let index = updated.index(of: old.matches[cursor.index]) {
                    entry.cursor = (cursor.id, index)
                } else { entry.cursor = nil }
            }
            entry.snapshots = next; entry.signature = signature
            updateResult(entry)
        }
        paint(); showSelectedStatus()
        return matchCount > 0
    }
    private func paint() {
        let ordered = [selectedEntry] + fields.entries.filter { $0 !== selectedEntry }
        var sessions: [UUID: SSHSession] = [:]
        var layers: [UUID: [(slot: Int, snapshot: TerminalSearchSnapshot, current: Int?, palette: TerminalSearchPalette)]] = [:]
        for entry in ordered {
            let palette = colors.palette(for: entry.slot)
            for (session, snapshot) in entry.snapshots {
                let current = entry === selectedEntry && entry.cursor?.id == session.id ? entry.cursor?.index : nil
                sessions[session.id] = session
                layers[session.id, default: []].append((entry.slot, snapshot, current, palette))
            }
        }
        for (id, session) in paintedSessions where sessions[id] == nil { session.terminal.clearSearchHighlights() }
        for (id, session) in sessions { session.terminal.setSearchHighlights(layers[id] ?? []) }
        paintedSessions = sessions
    }
    private func updateResult(_ entry: TerminalSearchEntry) {
        let snapshots = entry.snapshots, count = entry.matchCount
        if snapshots.contains(where: { $0.snapshot.limited }) {
            entry.setStatus(L10n.text("terminal_improvements.search_limited", String(count)), compact: "\(count)+")
        } else if count == 0 {
            entry.setStatus(L10n.text("terminal_search_controller.no_matches_found"), compact: L10n.text("terminal_search_controller.no_results"))
        } else if let cursor = entry.cursor, let position = snapshots.firstIndex(where: { $0.session.id == cursor.id }) {
            let prior = snapshots.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count }
            let compact = "\(prior + cursor.index + 1) / \(count)"
            entry.setStatus(compact + " · " + snapshots[position].session.displayName, compact: compact)
        } else {
            entry.setStatus(L10n.plural("terminal_search_controller.matches_press_enter_or_use_the_arrow_buttons_to", count: count), compact: String(count))
        }
    }
    private func showSelectedStatus() {
        let entry = selectedEntry
        result.stringValue = entry.detail; result.toolTip = entry.detail
        inlineBar.updateStatus(entry.count.stringValue, detail: entry.detail, error: entry.hasError)
    }
    @discardableResult
    func find(backward: Bool) async -> Bool {
        debounce?.cancel(); debounce = nil
        guard await refreshMatches(), let workspace else { return false }
        let ticket = requestID
        let matches = selectedEntry.snapshots.filter { !$0.snapshot.matches.isEmpty }
        var flat: Int
        if let cursor, let position = matches.firstIndex(where: { $0.session.id == cursor.id }) {
            flat = matches.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count } + cursor.index + (backward ? -1 : 1)
        } else {
            let position = matches.firstIndex(where: { $0.session.id == workspace.selected?.id }) ?? (backward ? matches.count - 1 : 0)
            flat = matches.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count } + (backward ? matches[position].snapshot.matches.count - 1 : 0)
        }
        if flat < 0 || flat >= matchCount {
            guard wrap.state == .on else {
                let edge = L10n.text(backward ? "terminal_search_controller.beginning" : "terminal_search_controller.end")
                selectedEntry.setStatus(L10n.text("terminal_search_controller.reached_the_wrap_around_is_disabled", edge),
                                        compact: L10n.text("terminal_search_controller.boundary"))
                showSelectedStatus(); return false
            }
            flat = (flat + matchCount) % matchCount
        }
        var remaining = flat
        for (session, snapshot) in matches {
            if remaining >= snapshot.matches.count { remaining -= snapshot.matches.count; continue }
            navigating = true; workspace.activateSearchResult(session.id); navigating = false
            // Activation can resize a hidden terminal. Recompute before navigating if necessary.
            if !session.terminal.revealSearchMatch(snapshot, index: remaining, slot: selectedEntry.slot) {
                // Showing an inactive split/tab commits its actual grid size.
                // Re-search the now-visible text rather than requiring another Return.
                guard let updated = await session.terminal.searchSnapshotAsync(query.stringValue,
                        options: SearchOptions(caseSensitive: caseSensitive.state == .on, regex: regex.state == .on), slot: selectedEntry.slot),
                      !Task.isCancelled, requestID == ticket, active, !stopped, !updated.matches.isEmpty,
                      workspace.session(session.id) === session,
                      let index = selectedEntry.snapshots.firstIndex(where: { $0.session.id == session.id }) else {
                    if requestID == ticket, active, !stopped { cursor = nil; schedule() }; return false
                }
                remaining = min(remaining, updated.matches.count - 1)
                selectedEntry.snapshots[index].snapshot = updated
                guard session.terminal.revealSearchMatch(updated, index: remaining, slot: selectedEntry.slot) else { schedule(); return false }
            }
            cursor = (session.id, remaining); paint(); updateResult(selectedEntry); showSelectedStatus(); return true
        }
        return false
    }
    func dismiss() {
        cancelRequests(); presentation = .hidden
        query.window?.makeFirstResponder(nil)
        inlineHost?.removeBar(); inlineHost = nil; window?.orderOut(nil)
        deactivateWells()
        if clearOnClose.state == .on { active = false; cursor = nil; clearHighlights() }
        if let workspace, !stopped, let selected = workspace.selected {
            workspace.window?.makeKeyAndOrderFront(nil); workspace.window?.makeFirstResponder(selected.terminal)
        }
    }
    func shutdown() {
        stopped = true; dismiss(); active = false; cursor = nil; clearHighlights()
        NotificationCenter.default.removeObserver(self)
    }
    func windowWillClose(_ notification: Notification) { dismiss() }
}
