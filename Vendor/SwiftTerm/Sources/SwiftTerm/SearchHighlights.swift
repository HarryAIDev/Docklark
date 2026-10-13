// Docklark extension: immutable search results and decorations, separate from SelectionService.
#if !SWIFTTERM_EMBEDDED
import Foundation

public struct TerminalSearchMatch: Equatable, Sendable {
    public let start: Position
    /// Exclusive end in terminal cell coordinates, including soft-wrapped rows.
    public let end: Position
}
public struct TerminalSearchSnapshot: Equatable, Sendable {
    public let matches: [TerminalSearchMatch]
    let owner: UUID
    let revision: UInt64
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
    static let empty = SearchHighlights()
    init() {}
    init(snapshot: TerminalSearchSnapshot, current: Int?, cols: Int, palette: TerminalSearchPalette) {
        self.palette = palette; count = snapshot.matches.count; self.current = current
        for (index, match) in snapshot.matches.enumerated() {
            for row in match.start.row...match.end.row {
                let lower = row == match.start.row ? match.start.col : 0
                let upper = row == match.end.row ? match.end.col : cols
                if upper > lower { rows[row, default: []].append(SearchHighlightSpan(columns: lower..<upper, current: index == current)) }
            }
        }
    }
}
#endif
