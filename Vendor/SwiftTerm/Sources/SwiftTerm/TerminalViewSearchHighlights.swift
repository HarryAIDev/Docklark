#if !SWIFTTERM_EMBEDDED
#if os(macOS) || os(iOS) || os(visionOS)
import Foundation

/// Both references are accessed only under this terminal's lock. No view or
/// delegate is called from the worker, and matching never owns that lock.
private final class SearchSnapshotWorker: @unchecked Sendable {
    let terminal: Terminal
    let search: SearchService
    init(terminal: Terminal, search: SearchService) { self.terminal = terminal; self.search = search }
    func run(term: String, options: SearchOptions) -> TerminalSearchSnapshot? {
        for attempt in 0..<3 {
            guard !Task.isCancelled else { return nil }
            let (revision, work) = terminal.terminalLock.withLock {
                (search.currentRevision, search.prepareAsync(term: term, options: options))
            }
            let result = SearchHighlightIndex.evaluate(work)
            guard !Task.isCancelled else { return nil }
            let (stable, snapshot) = terminal.terminalLock.withLock {
                (revision == search.currentRevision, search.installAsync(result))
            }
            if stable || result.limited || attempt == 2 { return snapshot }
        }
        return nil
    }
}

extension TerminalView {
    public var persistentHighlightSummary: [UUID: Int] {
        withTerminal { _ in Dictionary(uniqueKeysWithValues: search.ruleServices.map { ($0.0.id, $0.1.highlights.count) }) }
    }
    /// Independent services ensure persistent rules never overwrite Find's query or selection.
    public func refreshPersistentHighlights(_ rules: [TerminalHighlightRule]) async {
        let services = withTerminal { _ -> [(TerminalHighlightRule, SearchService)] in
            let next = Array(rules.prefix(100)).map { ($0, search.service(for: $0)) }
            search.ruleServices = next; return next
        }
        for (rule, service) in services {
            guard !Task.isCancelled else { return }
            let worker = withTerminal { SearchSnapshotWorker(terminal: $0, search: service) }
            let task = Task.detached(priority: .utility) { worker.run(term: rule.pattern, options: rule.options) }
            let snapshot = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, let snapshot else { continue }
            withTerminal { terminal in
                guard search.ruleServices.contains(where: { $0.0 == rule && $0.1 === service }), service.accepts(snapshot) else { return }
                let palette = TerminalSearchPalette(matchBackground: rule.background ?? 0, currentBackground: rule.background ?? 0,
                    matchForeground: rule.foreground, currentForeground: rule.foreground)
                service.highlights = SearchHighlights(snapshot: snapshot, current: nil, cols: terminal.cols, palette: palette)
            }
        }
        requestRedraw()
    }
    public func revealSemanticPrompt(backward: Bool) {
        let row = backward ? previousSemanticPromptRow() : nextSemanticPromptRow()
        // These anchors are relative to the viewport's first row. Align the
        // prompt there so repeated actions step one command at a time.
        if let row { scrollTo(row: row) }
    }
    /// Select output cells from the most recent OSC 133 command without touching
    /// the clipboard. Cell roles move with scrollback/reflow, unlike saved rows.
    @discardableResult
    public func selectLastCommandOutput() -> Bool {
        let found = withTerminal { terminal -> Bool in
            let buffer = terminal.displayBuffer
            var start: Position?, end: Position?
            outer: for row in stride(from: buffer.lines.count - 1, through: 0, by: -1) {
                let line = buffer.lines[row]
                for col in stride(from: line.count - 1, through: 0, by: -1) {
                    let cell = line.packedView(at: col)
                    if cell.semanticContent == .output {
                        if end == nil { end = Position(col: min(terminal.cols, col + max(1, Int(cell.width))), row: row) }
                        start = Position(col: col, row: row)
                    } else if start != nil && cell.semanticContent != .none { break outer }
                }
            }
            guard let start, let end else { return false }
            selection.setSelection(start: start, end: end); return true
        }
        if found { requestRedraw() }; return found
    }
    public func resetProtocolState() {
        withTerminal { $0.resetConnectionState(); search.reset() }
        requestRedraw()
    }
    public func searchSnapshotAsync(_ term: String, options: SearchOptions = SearchOptions()) async -> TerminalSearchSnapshot? {
        let worker = withTerminal { SearchSnapshotWorker(terminal: $0, search: search) }
        let task = Task.detached(priority: .userInitiated) { worker.run(term: term, options: options) }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    /// Captures every retained match without moving the viewport or changing mouse selection.
    public func searchSnapshot(_ term: String, options: SearchOptions = SearchOptions()) -> TerminalSearchSnapshot {
        withTerminal { _ in search.highlightSnapshot(term: term, options: options) }
    }
    /// Stale snapshots are rejected after output or grid changes. Does not change selection.
    @discardableResult
    public func setSearchHighlights(_ snapshot: TerminalSearchSnapshot, current: Int?, palette: TerminalSearchPalette) -> Bool {
        let status = withTerminal { terminal -> (accepted: Bool, changed: Bool) in
            guard search.accepts(snapshot) else { return (false, false) }
            let next = SearchHighlights(snapshot: snapshot, current: current, cols: terminal.cols, palette: palette)
            let changed = next != search.highlights
            search.highlights = next
            return (true, changed)
        }
        if status.changed { requestRedraw() }
        return status.accepted
    }
    public func clearSearchHighlights() {
        let changed = withTerminal { _ in
            let changed = search.highlights != .empty; search.highlights = .empty; return changed
        }
        if changed { requestRedraw() }
    }
    public var searchHighlightSummary: (total: Int, current: Int?) {
        withTerminal { _ in (search.highlights.count, search.highlights.current) }
    }
    @discardableResult
    public func revealSearchMatch(_ snapshot: TerminalSearchSnapshot, index: Int) -> Bool {
        let row: Int? = withTerminal { _ in
            guard search.accepts(snapshot), snapshot.matches.indices.contains(index) else { return nil }
            return snapshot.matches[index].start.row
        }
        guard let row else { return false }
        scrollToReveal(row: row); return true
    }
}
#endif
#endif
