// Docklark extension: immutable search results and decorations, separate from SelectionService.
#if !SWIFTTERM_EMBEDDED
import Foundation

public struct TerminalHighlightRule: Equatable, Sendable {
    public let id: UUID
    public let pattern: String
    public let options: SearchOptions
    public let foreground: UInt32
    public let background: UInt32?
    public init(id: UUID, pattern: String, options: SearchOptions, foreground: UInt32, background: UInt32?) {
        self.id = id; self.pattern = pattern; self.options = options; self.foreground = foreground; self.background = background
    }
}
struct PersistentHighlightLayer: Equatable, Sendable {
    var highlights: SearchHighlights
    var foregroundOnly: Bool
}

public struct TerminalSearchMatch: Equatable, Sendable {
    public let start: Position
    /// Exclusive end in terminal cell coordinates, including soft-wrapped rows.
    public let end: Position
    // Retains only the immutable identity, never a mutable BufferLine.
    let anchor: SearchMatchAnchor?
    init(start: Position, end: Position, anchor: SearchMatchAnchor? = nil) {
        self.start = start; self.end = end; self.anchor = anchor
    }
}
public struct TerminalSearchSnapshot: Equatable, Sendable {
    public var limited: Bool = false
    public var error: String? = nil
    public let matches: [TerminalSearchMatch]
    let owner: UUID
    let revision: UInt64
    let term: String
    let options: SearchOptions

    /// Match identity survives appended output and scrollback row renumbering.
    /// Recycled rows, changed matched text, and column reflow cannot reuse it.
    public func index(of previous: TerminalSearchMatch) -> Int? {
        guard let anchor = previous.anchor else { return nil }
        return matches.firstIndex { $0.anchor == anchor }
    }
}
struct SearchMatchAnchor: Equatable, Sendable {
    let line: BufferLine.RenderIdentity
    let recycleGeneration: UInt64
    let cols: Int
    let column: Int
    let size: Int
    let text: String
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line === rhs.line && lhs.recycleGeneration == rhs.recycleGeneration &&
        lhs.cols == rhs.cols && lhs.column == rhs.column && lhs.size == rhs.size && lhs.text == rhs.text
    }
}
public struct TerminalSearchPalette: Equatable, Sendable {
    public let matchBackground, currentBackground, matchForeground, currentForeground: UInt32
    public init(matchBackground: UInt32, currentBackground: UInt32, matchForeground: UInt32, currentForeground: UInt32) {
        self.matchBackground = matchBackground; self.currentBackground = currentBackground
        self.matchForeground = matchForeground; self.currentForeground = currentForeground
    }
    static let standard = TerminalSearchPalette(matchBackground: 0xFFD54F, currentBackground: 0x00A6B2,
                                                matchForeground: 0, currentForeground: 0)
}
struct SearchHighlightSpan: Equatable, Sendable {
    let columns: Range<Int>
    let current: Bool
}
struct SearchHighlights: Equatable, Sendable {
    var rows: [Int: [SearchHighlightSpan]] = [:]
    var palette = TerminalSearchPalette.standard
    var count = 0
    var current: Int?
    var snapshot: TerminalSearchSnapshot?
    static let empty = SearchHighlights()
    init() {}
    init(snapshot: TerminalSearchSnapshot, current: Int?, cols: Int, palette: TerminalSearchPalette) {
        self.snapshot = snapshot
        self.palette = palette; count = snapshot.matches.count
        self.current = current.flatMap { snapshot.matches.indices.contains($0) ? $0 : nil }
        for (index, match) in snapshot.matches.enumerated() {
            for row in match.start.row...match.end.row {
                let lower = row == match.start.row ? match.start.col : 0
                let upper = row == match.end.row ? match.end.col : cols
                if upper > lower { rows[row, default: []].append(SearchHighlightSpan(columns: lower..<upper, current: index == self.current)) }
            }
        }
    }
    // Revision/anchor changes alone do not require a visual redraw.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rows == rhs.rows && lhs.palette == rhs.palette && lhs.count == rhs.count && lhs.current == rhs.current
    }
}
#endif
