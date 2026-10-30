#if !SWIFTTERM_EMBEDDED
#if os(macOS) || os(iOS) || os(visionOS) || os(macCatalyst)
import Foundation
import CoreGraphics

/// Vertical placement of the terminal grid inside a macOS terminal view.
public enum TerminalViewportAlignment: Sendable {
    case top
    /// Follow the bottom of ordinary output once scrollback exists. History
    /// reading and application-controlled screens retain their top alignment.
    case bottomWhenFollowingOutput
}

/// Point geometry only: additional exposed history is never part of the PTY
/// grid. Use the committed grid, even while a newer resize waits in the mailbox.
struct TerminalViewportGeometry: Sendable, Equatable {
    let viewHeight: CGFloat
    let cellHeight: CGFloat
    let gridTop: CGFloat
    let isBottomAligned: Bool
    let historyRowsToDraw: Int

    init(viewHeight: CGFloat, cellHeight: CGFloat, rows: Int,
         bottomAligned: Bool = false, historyRows: Int = 0) {
        self.viewHeight = max(0, viewHeight)
        self.cellHeight = max(1, cellHeight)
        isBottomAligned = bottomAligned
        gridTop = bottomAligned ? CGFloat(max(0, rows)) * self.cellHeight : self.viewHeight
        historyRowsToDraw = bottomAligned
            ? min(max(0, historyRows), Int(ceil(max(0, self.viewHeight - gridTop) / self.cellHeight)))
            : 0
    }

    init(terminal: Terminal, viewHeight: CGFloat, cellHeight: CGFloat,
         alignment: TerminalViewportAlignment) {
        terminal.terminalLock.preconditionLocked()
        let buffer = terminal.displayBuffer
        let followsOutput = alignment == .bottomWhenFollowingOutput &&
            !terminal.isDisplayBufferAlternate && buffer.yBase > 0 && buffer.yDisp == buffer.yBase &&
            terminal.mouseMode == .off && buffer.scrollTop == 0 && buffer.scrollBottom == buffer.rows - 1
        self.init(viewHeight: viewHeight, cellHeight: cellHeight, rows: buffer.rows,
                  bottomAligned: followsOutput, historyRows: buffer.yDisp)
    }

    func rowOrigin(screenRow: Int) -> CGFloat {
        gridTop - CGFloat(screenRow + 1) * cellHeight
    }

    func screenRow(atY y: CGFloat) -> Int {
        // Truncation toward zero would map the partially exposed history row
        // above screen row zero onto the wrong line.
        Int(floor((gridTop - y) / cellHeight))
    }
}
#endif
#endif
