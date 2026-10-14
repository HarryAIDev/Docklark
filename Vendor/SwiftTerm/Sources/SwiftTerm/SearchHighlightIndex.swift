#if !SWIFTTERM_EMBEDDED
import Foundation

/// Incremental logical-line index. All access is under TerminalLock.
/// Row generations are inspected on refresh; only changed logical lines are
/// translated/searched. Rebuild the coordinate list from retained identities so
/// history trimming, line recycling, screen switches and reflow remain safe.
final class SearchHighlightIndex {
    private struct Stamp: Equatable {
        let identity: BufferLine.RenderIdentity
        let generation: UInt64
        let recycle: UInt64
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.identity === rhs.identity && lhs.generation == rhs.generation && lhs.recycle == rhs.recycle
        }
    }
    private struct Entry {
        let stamps: [Stamp]
        let results: [SearchResult] // Rows relative to this logical line's start.
    }
    private let terminal: Terminal
    private let engine: SearchEngine
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var query: String?
    private var options = SearchOptions()
    private var cols = 0
    private(set) var recomputedLineCount = 0

    init(terminal: Terminal, engine: SearchEngine) {
        self.terminal = terminal; self.engine = engine
    }
    func reset() {
        entries.removeAll(); query = nil; cols = 0; recomputedLineCount = 0
    }
    func matches(term: String, options: SearchOptions) -> [TerminalSearchMatch] {
        let cols = max(terminal.cols, 1)
        if query != term || self.options != options || self.cols != cols {
            entries.removeAll(); query = term; self.options = options; self.cols = cols
        }
        recomputedLineCount = 0
        let buffer = terminal.displayBuffer
        var next: [ObjectIdentifier: Entry] = [:]
        var matches: [TerminalSearchMatch] = []
        var row = 0
        while row < buffer.lines.count {
            let start = row
            var stamps: [Stamp] = []
            repeat {
                let line = buffer.lines[row]
                stamps.append(Stamp(identity: line.renderIdentity, generation: line.generation, recycle: line.recycleGeneration))
                row += 1
            } while row < buffer.lines.count && buffer.lines[row].isWrapped
            let key = ObjectIdentifier(stamps[0].identity)
            let entry: Entry
            if let cached = entries[key], cached.stamps == stamps {
                entry = cached
            } else {
                recomputedLineCount += 1
                let results = engine.findAllInLogicalLine(term: term, rows: start..<row, options: options).map {
                    SearchResult(term: $0.term, col: $0.col, row: $0.row - start, size: $0.size)
                }
                entry = Entry(stamps: stamps, results: results)
            }
            next[key] = entry
            for result in entry.results {
                let matchRow = start + result.row
                let line = buffer.lines[matchRow]
                let end = result.col + max(result.size, 0)
                let anchor = SearchMatchAnchor(line: line.renderIdentity, recycleGeneration: line.recycleGeneration,
                    cols: cols, column: result.col, size: result.size, text: result.term)
                matches.append(TerminalSearchMatch(start: Position(col: result.col, row: matchRow),
                    end: Position(col: end % cols, row: matchRow + end / cols), anchor: anchor))
            }
        }
        // Evict removed lines, including their retained immutable identities.
        entries = next
        return matches
    }
}
#endif
