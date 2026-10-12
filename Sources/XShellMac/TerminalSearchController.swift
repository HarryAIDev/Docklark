import AppKit
import SwiftTerm

/// Searches existing terminal scrollback; never executes a remote grep or copies matches.
@MainActor
final class TerminalSearchController: NSWindowController, NSSearchFieldDelegate, NSWindowDelegate {
    private weak var workspace: SessionWindowController?
    let query = NSSearchField()
    let caseSensitive = NSButton(checkboxWithTitle: "区分大小写", target: nil, action: nil)
    let regex = NSButton(checkboxWithTitle: "正则表达式", target: nil, action: nil)
    let wrap = NSButton(checkboxWithTitle: "循环查找", target: nil, action: nil)
    let incremental = NSButton(checkboxWithTitle: "输入时查找", target: nil, action: nil)
    let clearOnClose = NSButton(checkboxWithTitle: "关闭时清除高亮", target: nil, action: nil)
    let scope = NSPopUpButton(frame: .zero, pullsDown: false)
    private let result = label("查找终端已保留的输出；每个标签最多导航 1000 个匹配。", small: true)
    private var cursor: (id: UUID, index: Int)?
    private var debounce: Task<Void, Never>?
    init(workspace: SessionWindowController) {
        self.workspace = workspace
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 170),
                            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "查找 · Docklark"; panel.isReleasedWhenClosed = false; panel.hidesOnDeactivate = false
        super.init(window: panel); panel.delegate = self
        query.placeholderString = "查找内容"; query.delegate = self
        query.target = self; query.action = #selector(nextAction)
        scope.addItems(withTitles: ["当前标签", "本窗口所有标签"])
        scope.target = self; scope.action = #selector(optionsChanged)
        wrap.state = .on; incremental.state = .on; clearOnClose.state = .on
        for button in [caseSensitive, regex, wrap, incremental] { button.target = self; button.action = #selector(optionsChanged) }
        let buttons = NSStackView(views: [caseSensitive, regex, wrap, incremental]); buttons.spacing = 12
        let previous = ActionButton("向上 / 上一个") { [weak self] in self?.find(backward: true) }
        let next = ActionButton("向下 / 下一个") { [weak self] in self?.find(backward: false) }
        let close = ActionButton("关闭") { [weak self] in self?.window?.performClose(nil) }
        let controls = NSStackView(views: [scope, previous, next, close]); controls.spacing = 10
        let stack = NSStackView(views: [query, buttons, controls, clearOnClose, result])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        query.widthAnchor.constraint(equalToConstant: 590).isActive = true
        pin(stack, to: panel.contentView!, inset: 12)
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }
    func present(prefill: String?) {
        if let prefill, !prefill.isEmpty, !prefill.contains("\n"), prefill.utf8.count <= 512 { query.stringValue = prefill; reset() }
        window?.center(); showWindow(nil); window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(query)
    }
    @objc private func nextAction() { find(backward: false) }
    @objc private func optionsChanged() { reset(); schedule() }
    func controlTextDidChange(_ notification: Notification) { reset(); schedule() }
    private func reset() {
        cursor = nil
        workspace?.sessions.forEach { $0.terminal.clearSearch() }
    }
    private func schedule() {
        debounce?.cancel()
        guard incremental.state == .on else { return }
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.find(backward: false)
        }
    }
    @discardableResult
    func find(backward: Bool) -> Bool {
        guard let workspace else { return false }
        let text = query.stringValue
        guard !text.isEmpty else { reset(); result.stringValue = "请输入查找内容。"; return false }
        guard text.utf8.count <= 512 else { result.stringValue = "查找内容最多 512 字节。"; return false }
        let options = SearchOptions(caseSensitive: caseSensitive.state == .on, regex: regex.state == .on)
        if options.regex {
            do { _ = try NSRegularExpression(pattern: text, options: options.caseSensitive ? [] : [.caseInsensitive]) }
            catch { result.stringValue = "正则表达式无效：\(error.localizedDescription)"; return false }
        }
        let candidates = scope.indexOfSelectedItem == 0 ? workspace.selected.map { [$0] } ?? [] : workspace.sessions
        let matches = candidates.map { ($0, $0.terminal.searchMatchSummary(text, options: options).total) }.filter { $0.1 > 0 }
        let count = matches.reduce(0) { $0 + $1.1 }
        guard count > 0 else { result.stringValue = "未找到匹配。"; return false }
        var flat = 0
        if let cursor, let position = matches.firstIndex(where: { $0.0.id == cursor.id }), cursor.index < matches[position].1 {
            flat = matches.prefix(position).reduce(0) { $0 + $1.1 } + cursor.index + (backward ? -1 : 1)
        } else {
            let index = matches.firstIndex(where: { $0.0.id == workspace.selected?.id }) ?? (backward ? matches.count - 1 : 0)
            flat = matches.prefix(index).reduce(0) { $0 + $1.1 } + (backward ? matches[index].1 - 1 : 0)
        }
        if flat < 0 || flat >= count {
            guard wrap.state == .on else { result.stringValue = "已到达\(backward ? "开头" : "末尾")；未开启循环查找。"; return false }
            flat = (flat + count) % count
        }
        var remaining = flat
        for (session, total) in matches {
            if remaining >= total { remaining -= total; continue }
            // Search's existing selection is local UI state and never touches NSPasteboard.
            session.terminal.clearSearch()
            var found = false
            for _ in 0...remaining { found = session.terminal.findNext(text, options: options) }
            guard found else { result.stringValue = "终端输出已变化，请重新查找。"; cursor = nil; return false }
            cursor = (session.id, remaining)
            workspace.activateSearchResult(session.id)
            result.stringValue = "\(flat + 1) / \(count) · \(session.displayName)（每标签最多 1000 个）"
            return true
        }
        return false
    }
    func windowWillClose(_ notification: Notification) {
        debounce?.cancel()
        if clearOnClose.state == .on { reset() }
        if let workspace, let selected = workspace.selected { workspace.window?.makeFirstResponder(selected.terminal) }
    }
}
