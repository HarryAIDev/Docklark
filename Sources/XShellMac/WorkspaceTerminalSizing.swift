import AppKit
import SwiftTerm

@MainActor
enum WorkspaceTerminalSizing {
    static let columns = 15
    static let rows = 2
    // Empty home tabs use the same grid as a new 14-point terminal.
    private static let reference = TerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 14, weight: .regular),
        options: TerminalOptions(cols: columns, rows: rows))
    static func minimum(for terminal: DocklarkTerminalView?) -> NSSize {
        let frame = (terminal ?? reference).getOptimalFrameSize(cols: columns, rows: rows)
        return NSSize(width: ceil(frame.width), height: ceil(frame.height))
    }
}
