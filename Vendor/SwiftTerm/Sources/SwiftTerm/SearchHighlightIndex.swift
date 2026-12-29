#if !SWIFTTERM_EMBEDDED
import Foundation

/// Mutable cache access always holds TerminalLock. Text matching operates only
/// on owned values after releasing that lock, never on BufferLine references.
final class SearchHighlightIndex {
    struct Stamp: Equatable, Sendable {
        let identity: BufferLine.RenderIdentity
        let generation: UInt64
        let recycle: UInt64
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.identity === rhs.identity && lhs.generation == rhs.generation && lhs.recycle == rhs.recycle
        }
    }
    struct Text: Sendable {
        let value: String
        // UTF-16 indices map to cell boundaries, including grapheme clusters,
        // wide cells and the padding before a wide character wraps.
        let starts: [Int]
        let ends: [Int]
    }
    struct Line: Sendable {
        let stamps: [Stamp]
        let text: Text?
        let cached: [SearchResult]?
    }
    struct Work: Sendable {
        let term: String
        let options: SearchOptions
        let cols: Int
        let lines: [Line]
        let limited: Bool
    }
    struct Result: Sendable {
        let work: Work
        let results: [[SearchResult]]
        let limited: Bool
        let error: String?
    }
    private struct Entry {
        let stamps: [Stamp]
        let results: [SearchResult]
    }
    private let terminal: Terminal
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var query: String?
    private var options = SearchOptions()
    private var cols = 0
    private(set) var recomputedLineCount = 0
    private(set) var limited = false
    private(set) var error: String?
    init(terminal: Terminal, engine: SearchEngine) { self.terminal = terminal }
    func reset() { entries.removeAll(); query = nil; cols = 0; recomputedLineCount = 0 }
    func matchesQuery(_ snapshot: TerminalSearchSnapshot) -> Bool {
        query == snapshot.term && options == snapshot.options && cols == terminal.cols
    }

    func prepare(term: String, options: SearchOptions) -> Work {
        let cols = max(terminal.cols, 1)
        if query != term || self.options != options || self.cols != cols {
            reset(); query = term; self.options = options; self.cols = cols
        }
        let buffer = terminal.displayBuffer
        var lines: [Line] = [], row = 0, units = 0, limited = false
        recomputedLineCount = 0
        // Keep lock occupancy bounded even for an unusually large scrollback.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.04
        while row < buffer.lines.count {
            if Task.isCancelled || units > 8 * 1024 * 1024 || ProcessInfo.processInfo.systemUptime >= deadline {
                limited = true; break
            }
            let start = row
            var stamps: [Stamp] = []
            repeat {
                let line = buffer.lines[row]
                stamps.append(Stamp(identity: line.renderIdentity, generation: line.generation, recycle: line.recycleGeneration))
                row += 1
            } while row < buffer.lines.count && buffer.lines[row].isWrapped
            guard row - start <= 262_144 / cols else { limited = true; continue }
            let cached = entries[ObjectIdentifier(stamps[0].identity)]
            if let cached, cached.stamps == stamps {
                lines.append(Line(stamps: stamps, text: nil, cached: cached.results)); continue
            }
            recomputedLineCount += 1
            var text = "", starts: [Int] = [], ends: [Int] = []
            for y in start..<row {
                let line = buffer.lines[y]
                var col = 0
                let endColumn = y == row - 1 ? line.getTrimmedLength() : line.count
                while col < endColumn {
                    let cell = line.packedView(at: col), width = max(1, Int(line.packedWidth(at: col)))
                    if col == line.count - 1, cell.code == 0, width == 1,
                       y + 1 < row, buffer.lines[y + 1].getWidth(index: 0) == 2 { break }
                    let value = cell.getText().replacingOccurrences(of: "\0", with: " ")
                    let offset = (y - start) * cols + col
                    for _ in value.utf16 { starts.append(offset); ends.append(offset + width) }
                    text += value; col += width
                }
            }
            while text.last == " " { text.removeLast(); starts.removeLast(); ends.removeLast() }
            units += starts.count
            lines.append(Line(stamps: stamps, text: Text(value: text, starts: starts, ends: ends), cached: nil))
        }
        return Work(term: term, options: options, cols: cols, lines: lines, limited: limited)
    }
    static func evaluate(_ work: Work) -> Result {
        let query = BoundedSearch(term: work.term, options: work.options)
        var results: [[SearchResult]] = []
        for line in work.lines {
            if Task.isCancelled || query.shouldStop() { break }
            if let cached = line.cached {
                results.append(Array(cached.prefix(query.reserveCached(cached.count)))); continue
            }
            guard let text = line.text else { results.append([]); continue }
            let matches = query.ranges(in: text.value).compactMap { range -> SearchResult? in
                guard range.location < text.starts.count, NSMaxRange(range) <= text.ends.count else { return nil }
                let start = text.starts[range.location], end = text.ends[NSMaxRange(range) - 1]
                return SearchResult(term: (text.value as NSString).substring(with: range), col: start % work.cols,
                                    row: start / work.cols, size: end - start)
            }
            results.append(matches)
        }
        return Result(work: work, results: results, limited: work.limited || query.limited, error: query.error)
    }
    @discardableResult
    func install(_ result: Result) -> Bool {
        guard query == result.work.term, options == result.work.options, cols == result.work.cols else { return false }
        var next: [ObjectIdentifier: Entry] = [:]
        for (line, matches) in zip(result.work.lines, result.results) {
            next[ObjectIdentifier(line.stamps[0].identity)] = Entry(stamps: line.stamps, results: matches)
        }
        entries = next; limited = result.limited; error = result.error
        return true
    }
    func cachedMatches() -> [TerminalSearchMatch] {
        let buffer = terminal.displayBuffer
        guard terminal.cols == cols else { return [] }
        var row = 0, matches: [TerminalSearchMatch] = []
        while row < buffer.lines.count {
            let start = row
            var stamps: [Stamp] = []
            repeat {
                let line = buffer.lines[row]
                stamps.append(Stamp(identity: line.renderIdentity, generation: line.generation, recycle: line.recycleGeneration))
                row += 1
            } while row < buffer.lines.count && buffer.lines[row].isWrapped
            guard let entry = entries[ObjectIdentifier(stamps[0].identity)], entry.stamps == stamps else { continue }
            for result in entry.results {
                let matchRow = start + result.row
                let line = buffer.lines[matchRow], end = result.col + max(result.size, 0)
                let anchor = SearchMatchAnchor(line: line.renderIdentity, recycleGeneration: line.recycleGeneration,
                    cols: cols, column: result.col, size: result.size, text: result.term)
                matches.append(TerminalSearchMatch(start: Position(col: result.col, row: matchRow),
                    end: Position(col: end % cols, row: matchRow + end / cols), anchor: anchor))
            }
        }
        return matches
    }
    func matches(term: String, options: SearchOptions) -> [TerminalSearchMatch] {
        let result = Self.evaluate(prepare(term: term, options: options))
        install(result); return cachedMatches()
    }
}
#endif
