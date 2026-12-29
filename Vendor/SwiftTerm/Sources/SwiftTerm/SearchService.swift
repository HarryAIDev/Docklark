//
//  SearchService.swift
//  SwiftTerm
//
//  Ported and adapted from the xterm.js search addon infrastructure.
//

#if !SWIFTTERM_EMBEDDED
import Foundation

/// Search state is guarded by `terminal.terminalLock`; callers must hold it.
final class SearchService {
    private enum Constants {
        static let defaultHighlightLimit = 1000
    }

    private let snapshotOwner = UUID()
    private var revision: UInt64 = 0
    var currentRevision: UInt64 { revision }
    private var cachedHighlights: (term: String, options: SearchOptions, snapshot: TerminalSearchSnapshot)?
    private var storedHighlights = SearchHighlights.empty
    var asynchronousHighlights = false
    // Slot zero is the original Find service. Other fields retain their own line
    // index and anchors, independently of the workbench's persistent rules.
    var findSlots: [Int: SearchService] = [:]
    var findOrder = [0]
    func findService(_ slot: Int) -> SearchService {
        if slot == 0 { return self }
        if let service = findSlots[slot] { return service }
        let service = SearchService(terminal: terminal)
        findSlots[slot] = service
        return service
    }
    var findHighlights: [SearchHighlights] {
        findOrder.map { findService($0).highlights }
    }
    var ruleServices: [(TerminalHighlightRule, SearchService)] = []
    var persistentHighlights: [PersistentHighlightLayer] {
        ruleServices.map { PersistentHighlightLayer(highlights: $0.1.highlights, foregroundOnly: $0.0.background == nil) }
    }
    func service(for rule: TerminalHighlightRule) -> SearchService {
        if let old = ruleServices.first(where: { $0.0 == rule }) { return old.1 }
        return SearchService(terminal: terminal)
    }
    /// Render snapshot capture already owns TerminalLock. Refresh here, after parsing,
    /// so a frame can never combine new text with cleared or stale decorations.
    /// Several output batches before one frame are coalesced into one index update.
    var highlights: SearchHighlights {
        get {
            if let previous = storedHighlights.snapshot, previous.revision != revision {
                let next = asynchronousHighlights ? cachedSnapshot(term: previous.term, options: previous.options) : highlightSnapshot(term: previous.term, options: previous.options)
                let current = storedHighlights.current.flatMap { index -> Int? in
                    guard previous.matches.indices.contains(index) else { return nil }
                    return next.index(of: previous.matches[index])
                }
                storedHighlights = SearchHighlights(snapshot: next, current: current,
                    cols: terminal.cols, palette: storedHighlights.palette)
            }
            return storedHighlights
        }
        set { storedHighlights = newValue }
    }
    var lastHighlightRecomputedLineCount: Int { highlightIndex.recomputedLineCount }
    func accepts(_ snapshot: TerminalSearchSnapshot) -> Bool { snapshot.owner == snapshotOwner && snapshot.revision == revision }
    func liveSnapshot(for snapshot: TerminalSearchSnapshot) -> TerminalSearchSnapshot? {
        guard snapshot.owner == snapshotOwner else { return nil }
        if snapshot.revision == revision { return snapshot }
        // Output may arrive between two fields of the same scan. Rebuild from
        // unchanged row identities only, never apply coordinates from an old grid.
        guard asynchronousHighlights, highlightIndex.matchesQuery(snapshot) else { return nil }
        return cachedSnapshot(term: snapshot.term, options: snapshot.options)
    }
    func reusableSnapshot(term: String, options: SearchOptions) -> TerminalSearchSnapshot? {
        guard let cache = cachedHighlights, cache.term == term, cache.options == options,
              !cache.snapshot.limited, accepts(cache.snapshot) else { return nil }
        return cache.snapshot
    }
    func highlightSnapshot(term: String, options: SearchOptions) -> TerminalSearchSnapshot {
        if let cache = cachedHighlights, cache.term == term, cache.options == options { return cache.snapshot }
        let matches = state.isValidSearchTerm(term) ? highlightIndex.matches(term: term, options: options) : []
        let snapshot = TerminalSearchSnapshot(limited: highlightIndex.limited, error: highlightIndex.error, matches: matches, owner: snapshotOwner, revision: revision,
                                              term: term, options: options)
        cachedHighlights = (term, options, snapshot); return snapshot
    }
    private func cachedSnapshot(term: String, options: SearchOptions) -> TerminalSearchSnapshot {
        TerminalSearchSnapshot(limited: highlightIndex.limited, error: highlightIndex.error, matches: highlightIndex.cachedMatches(),
                               owner: snapshotOwner, revision: revision, term: term, options: options)
    }
    func prepareAsync(term: String, options: SearchOptions) -> SearchHighlightIndex.Work {
        asynchronousHighlights = true
        return highlightIndex.prepare(term: term, options: options)
    }
    func installAsync(_ result: SearchHighlightIndex.Result, capturedAt version: UInt64) -> TerminalSearchSnapshot? {
        guard highlightIndex.install(result) else { return nil }
        let snapshot = cachedSnapshot(term: result.work.term, options: result.work.options)
        cachedHighlights = version == revision ? (result.work.term, result.work.options, snapshot) : nil
        return snapshot
    }

    private let terminal: Terminal
    private let state = SearchState()
    private let lineCache: SearchLineCache
    private let engine: SearchEngine
    private let highlightIndex: SearchHighlightIndex
    private var lastSelection: SearchSelection?

    private(set) var lastResult: SearchResult?

    init (terminal: Terminal) {
        self.terminal = terminal
        let cache = SearchLineCache(terminal: terminal)
        self.lineCache = cache
        let engine = SearchEngine(terminal: terminal, lineCache: cache)
        self.engine = engine
        self.highlightIndex = SearchHighlightIndex(terminal: terminal, engine: engine)
    }

    /**
     * Invalidates the current search snapshot due to content or size changes.
     * The cache should be invalidated when either the content of the buffer or the buffer dimensions change
     * because the snapshot has direct mappings to buffer line and locations.
    */
    func invalidate () {
        // Invalidate coordinate snapshots immediately, not the live search intent.
        revision &+= 1; cachedHighlights = nil
        findSlots.values.forEach { $0.invalidate() }
        ruleServices.forEach { $0.1.invalidate() }
        lineCache.invalidate()
        lastResult = nil
        lastSelection = nil
    }

    func reset () {
        revision &+= 1; cachedHighlights = nil; storedHighlights = .empty
        findSlots.removeAll(); findOrder = [0]
        ruleServices.forEach { $0.1.reset() }
        highlightIndex.reset()
        lineCache.invalidate()
        state.reset()
        lastResult = nil
        lastSelection = nil
    }

    func updateLastSelection (_ selection: SearchSelection?) {
        lastSelection = selection
    }

    @discardableResult
    func findNext (term: String, options: SearchOptions = SearchOptions()) -> SearchResult? {
        guard state.isValidSearchTerm(term) else {
            lastResult = nil
            lastSelection = nil
            state.reset()
            return nil
        }

        state.lastSearchOptions = options
        let result = engine.findNextWithSelection(term: term, searchOptions: options, cachedSearchTerm: state.cachedSearchTerm, previousSelection: lastSelection)
        state.cachedSearchTerm = term

        lastResult = result
        lastSelection = result.map { selection(for: $0) }
        return result
    }

    @discardableResult
    func findPrevious (term: String, options: SearchOptions = SearchOptions()) -> SearchResult? {
        guard state.isValidSearchTerm(term) else {
            lastResult = nil
            lastSelection = nil
            state.reset()
            return nil
        }

        state.lastSearchOptions = options
        let result = engine.findPreviousWithSelection(term: term, searchOptions: options, cachedSearchTerm: state.cachedSearchTerm, previousSelection: lastSelection)
        state.cachedSearchTerm = term

        lastResult = result
        lastSelection = result.map { selection(for: $0) }
        return result
    }

    func findAll (term: String, options: SearchOptions = SearchOptions(), limit: Int = Constants.defaultHighlightLimit) -> [SearchResult] {
        guard state.isValidSearchTerm(term) else {
            return []
        }

        lineCache.initLinesCache()

        var results: [SearchResult] = []
        var prevResult: SearchResult?
        var result = engine.find(term: term, startRow: 0, startCol: 0, searchOptions: options)

        while let match = result {
            if results.count >= limit {
                break
            }
            if let prevResult, prevResult.row == match.row && prevResult.col == match.col {
                break
            }
            results.append(match)
            prevResult = match

            let nextPosition = advancePosition(from: Position(col: match.col, row: match.row), by: max(match.size, 1))
            result = engine.find(term: term, startRow: nextPosition.row, startCol: nextPosition.col, searchOptions: options)
        }

        return results
    }

    func selectionRange (for result: SearchResult) -> (start: Position, end: Position) {
        let start = Position(col: result.col, row: result.row)
        let end = advancePosition(from: start, by: max(result.size, 0))
        return (start, end)
    }

    private func selection (for result: SearchResult) -> SearchSelection {
        let range = selectionRange(for: result)
        return SearchSelection(start: range.start, end: range.end)
    }

    private func advancePosition (from position: Position, by cells: Int) -> Position {
        guard cells > 0 else {
            return position
        }
        let cols = max(terminal.cols, 1)
        let linearStart = position.row * cols + position.col
        let linearEnd = linearStart + cells
        let newRow = linearEnd / cols
        let newCol = linearEnd % cols
        return Position(col: newCol, row: newRow)
    }
}

#endif // !SWIFTTERM_EMBEDDED
