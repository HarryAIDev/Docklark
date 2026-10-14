import AppKit
import SwiftTerm

/// A window-scoped search. Decorations never become a mouse selection or a remote command.
@MainActor
final class TerminalSearchController: NSWindowController, NSSearchFieldDelegate, NSWindowDelegate {
    private weak var workspace: SessionWindowController?
    let query = NSSearchField()
    let caseSensitive = NSButton(checkboxWithTitle: "区分大小写", target: nil, action: nil)
    let regex = NSButton(checkboxWithTitle: "正则表达式", target: nil, action: nil)
    let wrap = NSButton(checkboxWithTitle: "循环查找", target: nil, action: nil)
    let clearOnClose = NSButton(checkboxWithTitle: "关闭时清除高亮", target: nil, action: nil)
    let scope = NSPopUpButton(frame: .zero, pullsDown: false)
    private let result = label("输入内容自动高亮；按回车或上下按钮定位。", small: true)
    let matchColor = NSColorWell()
    let currentColor = NSColorWell()
    private let colors: SearchColorSettings
    private var cursor: (id: UUID, index: Int)?
    private var snapshots: [(session: SSHSession, snapshot: TerminalSearchSnapshot)] = []
    private var signature = ""
    private var debounce: Task<Void, Never>?
    private var active = false
    private var navigating = false
    var matchCount: Int { snapshots.reduce(0) { $0 + $1.snapshot.matches.count } }
    var currentMatch: (id: UUID, index: Int)? { cursor }
    init(workspace: SessionWindowController, colors: SearchColorSettings = .shared) {
        self.workspace = workspace; self.colors = colors
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 210),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "查找 · Docklark"; panel.isReleasedWhenClosed = false; panel.level = .normal
        panel.tabbingMode = .disallowed
        super.init(window: panel); panel.delegate = self
        query.placeholderString = "查找内容"; query.delegate = self
        // NSSearchField otherwise sends its action after a typing delay as well as Return.
        // Text-change notifications update decorations; only an explicit submission navigates.
        query.sendsWholeSearchString = true; query.sendsSearchStringImmediately = false
        query.target = self; query.action = #selector(nextAction)
        scope.addItems(withTitles: ["当前标签", "本窗口所有标签"])
        scope.target = self; scope.action = #selector(optionsChanged)
        wrap.state = .on; clearOnClose.state = .on
        for button in [caseSensitive, regex] { button.target = self; button.action = #selector(optionsChanged) }
        let buttons = NSStackView(views: [caseSensitive, regex, wrap]); buttons.spacing = 12
        let previous = ActionButton("向上 / 上一个") { [weak self] in self?.find(backward: true) }
        let next = ActionButton("向下 / 下一个") { [weak self] in self?.find(backward: false) }
        let close = ActionButton("关闭") { [weak self] in self?.window?.performClose(nil) }
        let controls = NSStackView(views: [scope, previous, next, close]); controls.spacing = 10
        for well in [matchColor, currentColor] {
            well.widthAnchor.constraint(equalToConstant: 48).isActive = true
            well.heightAnchor.constraint(equalToConstant: 24).isActive = true
            well.target = self; well.action = #selector(colorEdited(_:))
        }
        let reset = ActionButton("恢复默认") { [weak self] in self?.colors.restoreDefaults() }
        let palette = NSStackView(views: [label("全部匹配颜色"), matchColor, label("当前匹配颜色"), currentColor, reset]); palette.spacing = 8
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
        refreshMatches()
    }
    @objc private func colorEdited(_ sender: NSColorWell) { colors.set(sender.color, current: sender === currentColor) }
    @objc private func colorsChanged() {
        matchColor.color = SearchColorSettings.color(colors.matchRGB); currentColor.color = SearchColorSettings.color(colors.currentRGB)
        if active { refreshMatches() } else { paint() }
    }
    @objc private func nextAction() {
        // Search-cell completion/accessibility actions are not navigation requests.
        guard let event = NSApp.currentEvent, event.type == .keyDown,
              event.keyCode == 36 || event.keyCode == 76 else { return }
        find(backward: event.modifierFlags.contains(.shift))
    }
    @objc private func optionsChanged() { inputChanged() }
    func controlTextDidChange(_ notification: Notification) { inputChanged() }
    private func inputChanged() {
        active = true; clearHighlights(); cursor = nil; signature = ""; schedule()
    }
    private func clearHighlights() {
        snapshots.forEach { $0.session.terminal.clearSearchHighlights() }; snapshots = []
    }
    func sessionWillLeave(_ id: UUID) {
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
            guard let self else { return }; self.debounce = nil; self.refreshMatches()
        }
    }
    /// Shared by incremental highlighting and navigation; deliberately does not reveal a result.
    @discardableResult
    func refreshMatches() -> Bool {
        guard let workspace else { return false }
        active = true
        let text = query.stringValue
        func reject(_ reason: String) -> Bool {
            clearHighlights(); cursor = nil; signature = ""; result.stringValue = reason; return false
        }
        guard !text.isEmpty else { return reject("请输入查找内容。") }
        guard text.utf8.count <= 512 else { return reject("查找内容最多 512 字节。") }
        let options = SearchOptions(caseSensitive: caseSensitive.state == .on, regex: regex.state == .on)
        if options.regex {
            do { _ = try NSRegularExpression(pattern: text, options: options.caseSensitive ? [] : [.caseInsensitive]) }
            catch { return reject("正则表达式无效：\(error.localizedDescription)") }
        }
        let candidates = scope.indexOfSelectedItem == 0 ? workspace.selected.map { [$0] } ?? [] : workspace.sessions
        let newSignature = "\(text)|\(options.caseSensitive)|\(options.regex)|\(scope.indexOfSelectedItem)|\(candidates.map(\.id))"
        let next = candidates.map { (session: $0, snapshot: $0.terminal.searchSnapshot(text, options: options)) }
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
        guard matchCount > 0 else { result.stringValue = "未找到匹配。"; return }
        if let cursor, let position = snapshots.firstIndex(where: { $0.session.id == cursor.id }) {
            let count = snapshots.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count }
            result.stringValue = "\(count + cursor.index + 1) / \(matchCount) · \(snapshots[position].session.displayName)"
        } else { result.stringValue = "共 \(matchCount) 个匹配；按回车或上下按钮定位。" }
    }
    @discardableResult
    func find(backward: Bool) -> Bool {
        debounce?.cancel(); debounce = nil
        guard refreshMatches(), let workspace else { return false }
        let matches = snapshots.filter { !$0.snapshot.matches.isEmpty }
        var flat: Int
        if let cursor, let position = matches.firstIndex(where: { $0.session.id == cursor.id }) {
            flat = matches.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count } + cursor.index + (backward ? -1 : 1)
        } else {
            let position = matches.firstIndex(where: { $0.session.id == workspace.selected?.id }) ?? (backward ? matches.count - 1 : 0)
            flat = matches.prefix(position).reduce(0) { $0 + $1.snapshot.matches.count } + (backward ? matches[position].snapshot.matches.count - 1 : 0)
        }
        if flat < 0 || flat >= matchCount {
            guard wrap.state == .on else { result.stringValue = "已到达\(backward ? "开头" : "末尾")；未开启循环查找。"; return false }
            flat = (flat + matchCount) % matchCount
        }
        var remaining = flat
        for (session, snapshot) in matches {
            if remaining >= snapshot.matches.count { remaining -= snapshot.matches.count; continue }
            navigating = true; workspace.activateSearchResult(session.id); navigating = false
            // Activation can resize a hidden terminal. Recompute before navigating if necessary.
            guard session.terminal.revealSearchMatch(snapshot, index: remaining) else {
                cursor = nil; schedule(); result.stringValue = "终端布局已变化，请再次查找。"; return false
            }
            cursor = (session.id, remaining); paint(); updateResult(); return true
        }
        return false
    }
    func windowWillClose(_ notification: Notification) {
        debounce?.cancel(); debounce = nil; matchColor.deactivate(); currentColor.deactivate()
        if clearOnClose.state == .on { active = false; cursor = nil; clearHighlights() }
        if let workspace, let selected = workspace.selected { workspace.window?.makeFirstResponder(selected.terminal) }
    }
}
