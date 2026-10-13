#if !SWIFTTERM_EMBEDDED
#if os(macOS) || os(iOS) || os(visionOS)
import Foundation

extension TerminalView {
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
