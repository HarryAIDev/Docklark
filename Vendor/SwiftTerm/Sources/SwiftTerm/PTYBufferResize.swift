#if !SWIFTTERM_EMBEDDED
import Foundation
#endif

/// Retained columns belong to a particular row revision, never to a screen row
/// number that a later scroll, erase or redraw can reuse.
final class PTYResizeState {
    struct Row {
        let line: BufferLine
        let columns: Int
        var generation: UInt64
    }
    struct Cursor {
        let line: BufferLine
        let generation: UInt64
        let column: Int
        let pendingWrap: Bool
        let displayedColumn: Int
        func restored(line: BufferLine, column: Int) -> Int? {
            self.line === line && generation == line.contentGeneration && displayedColumn == column ? self.column : nil
        }
    }
    var rows: [ObjectIdentifier: Row] = [:]
    var cursor: Cursor?
    var saved: Cursor?
    var reconciling = false
}

extension Buffer {
    private func ptyCursorParagraph() -> Range<Int> {
        guard !lines.isEmpty else { return 0..<0 }
        var first = min(lines.count - 1, max(0, yBase + y)), last = first + 1
        while first > 0 && lines[first].isWrapped { first -= 1 }
        while last < lines.count && lines[last].isWrapped { last += 1 }
        return first..<last
    }

    /// Called at a parser batch boundary. SGR/title-only output leaves retained
    /// cells alone; a changed row cannot bring an obsolete hidden tail back.
    @discardableResult
    func reconcilePTYResize() -> Bool {
        guard !reflowCursorLine, hasScrollback, !ptyResizeState.rows.isEmpty,
              !ptyResizeState.reconciling else { return false }
        ptyResizeState.reconciling = true
        defer { ptyResizeState.reconciling = false }
        let identities = Set((0..<lines.count).map { ObjectIdentifier(lines[$0]) })
        var changed = false
        for (identity, retained) in ptyResizeState.rows {
            guard identities.contains(identity) else { ptyResizeState.rows.removeValue(forKey: identity); continue }
            if retained.line.contentGeneration != retained.generation {
                changed = changed || retained.line.count > cols
                retained.line.resize(cols: cols, fill: PackedCell())
                ptyResizeState.rows.removeValue(forKey: identity)
            }
        }
        let active = Set(ptyCursorParagraph().map { ObjectIdentifier(lines[$0]) })
        if ptyResizeState.rows.keys.contains(where: { !active.contains($0) }) {
            reflowPTYParagraphs(to: cols)
            changed = true
        }
        return changed
    }

    func resizeForPTY(newCols: Int, newRows: Int) {
        reconcilePTYResize()
        // Preserve the established height-only behavior, including pulling
        // history into a taller viewport and removing unused bottom rows.
        if newRows != rows { resize(newCols: cols, newRows: newRows) }
        reflowPTYParagraphs(to: newCols)
    }

    private struct PTYAnchor {
        let line: BufferLine
        let column: Int
        let pendingWrap: Bool
    }

    /// History reflows as logical paragraphs. The active paragraph keeps its
    /// physical rows for the PTY's repaint and retains any unmodified overflow.
    private func reflowPTYParagraphs(to newCols: Int) {
        guard !lines.isEmpty else { cols = newCols; return }
        let oldCols = cols, followBottom = yDisp == yBase
        let cursorRow = min(lines.count - 1, yBase + y)
        let savedRow = min(lines.count - 1, max(0, yBase + savedY))
        let cursorLine = lines[cursorRow], savedLine = lines[savedRow]
        let cursorColumn = ptyResizeState.cursor?.restored(line: cursorLine, column: x) ?? x
        let savedColumn = ptyResizeState.saved?.restored(line: savedLine, column: savedX) ?? savedX
        let cursorPending = ptyResizeState.cursor?.restored(line: cursorLine, column: x) != nil
            ? ptyResizeState.cursor!.pendingWrap : x == oldCols
        let savedPending = ptyResizeState.saved?.restored(line: savedLine, column: savedX) != nil
            ? ptyResizeState.saved!.pendingWrap : savedX == oldCols
        let anchors = [PTYAnchor(line: cursorLine, column: cursorColumn, pendingWrap: cursorPending),
                       PTYAnchor(line: savedLine, column: savedColumn, pendingWrap: savedPending),
                       PTYAnchor(line: lines[min(yDisp, lines.count - 1)], column: 0, pendingWrap: false)]
        var mapped = [(row: Int, column: Int)](repeating: (0, 0), count: anchors.count)
        let active = ptyCursorParagraph()
        var output: [BufferLine] = []
        var protectedRows: [ObjectIdentifier: PTYResizeState.Row] = [:]

        func blank(wrapped: Bool, like source: BufferLine) -> BufferLine {
            let line = getBlankLine(packedBlank: PackedCell(), isWrapped: wrapped, bidiState: source.bidiState)
            line.resize(cols: newCols, fill: PackedCell())
            return line
        }
        var index = 0
        while index < lines.count {
            let start = index
            index += 1
            while index < lines.count && lines[index].isWrapped { index += 1 }
            let paragraph = (start..<index).map { lines[$0] }
            let base = output.count
            if active.contains(start) {
                for line in paragraph {
                    let identity = ObjectIdentifier(line)
                    let sourceColumns = ptyResizeState.rows[identity]?.columns ?? oldCols
                    if line.count < newCols { line.resize(cols: newCols, fill: PackedCell()) }
                    protectedRows[identity] = .init(line: line, columns: sourceColumns, generation: line.contentGeneration)
                    for (a, anchor) in anchors.enumerated() where anchor.line === line {
                        mapped[a] = (output.count, anchor.column)
                    }
                    output.append(line)
                }
                continue
            }

            var lengths: [Int] = [], offsets: [(anchor: Int, column: Int)] = [], total = 0
            for (row, line) in paragraph.enumerated() {
                let sourceColumns = ptyResizeState.rows[ObjectIdentifier(line)]?.columns ?? oldCols
                var length: Int
                if row + 1 == paragraph.count { length = line.getTrimmedLength() }
                else {
                    length = min(sourceColumns, line.count)
                    if length > 0, !line.hasContent(index: length - 1), line.getWidth(index: length - 1) == 1,
                       paragraph[row + 1].getWidth(index: 0) == 2 { length -= 1 }
                }
                for (a, anchor) in anchors.enumerated() where anchor.line === line {
                    offsets.append((a, total + anchor.column)); length = max(length, anchor.column)
                }
                lengths.append(length); total += length
            }
            // Keep untouched short rows (and their identity, images and caches).
            if paragraph.count == 1 && total <= newCols {
                let line = paragraph[0]; line.resize(cols: newCols, fill: PackedCell())
                for offset in offsets { mapped[offset.anchor] = (base, offset.column) }
                output.append(line); continue
            }

            var rebuilt = [blank(wrapped: paragraph[0].isWrapped, like: paragraph[0])]
            var destinationColumn = 0, destinationLengths: [Int] = []
            for (sourceRow, source) in paragraph.enumerated() {
                var sourceColumn = 0
                while sourceColumn < lengths[sourceRow] {
                    if destinationColumn == newCols ||
                        (destinationColumn == newCols - 1 && source.getWidth(index: sourceColumn) == 2) {
                        destinationLengths.append(destinationColumn)
                        rebuilt.append(blank(wrapped: true, like: paragraph[0])); destinationColumn = 0
                    }
                    var count = min(lengths[sourceRow] - sourceColumn, newCols - destinationColumn)
                    if count > 0, source.getWidth(index: sourceColumn + count - 1) == 2 { count -= 1 }
                    if count == 0 { count = min(2, lengths[sourceRow] - sourceColumn) }
                    let target = rebuilt[rebuilt.count - 1]
                    target.copyFrom(source, srcCol: sourceColumn, dstCol: destinationColumn, len: count)
                    if sourceColumn == 0, let images = source.images { target.images = (target.images ?? []) + images }
                    sourceColumn += count; destinationColumn += count
                }
            }
            destinationLengths.append(destinationColumn)
            for offset in offsets {
                var row = 0, column = offset.column
                while row + 1 < rebuilt.count && (column > destinationLengths[row] ||
                    (column == destinationLengths[row] && !(anchors[offset.anchor].pendingWrap && destinationLengths[row] == newCols))) {
                    column -= destinationLengths[row]; row += 1
                }
                mapped[offset.anchor] = (base + row, column)
            }
            output.append(contentsOf: rebuilt)
        }

        // Reflow can use spare blank rows, but must never throw away output
        // merely because the cursor is positioned above it.
        while yBase == 0, output.count > rows, output.count - 1 > mapped[0].row,
              let last = output.last, !last.isWrapped, last.getTrimmedLength() == 0 { output.removeLast() }
        while output.count < rows { output.append(blank(wrapped: false, like: cursorLine)) }
        let trimmed = max(0, output.count - lines.maxLength)
        if trimmed > 0 { output.removeFirst(trimmed); linesTop += trimmed }
        lines.count = 0
        for line in output { lines.push(line) }
        for i in mapped.indices { mapped[i].row = min(output.count - 1, max(0, mapped[i].row - trimmed)) }
        yBase = min(mapped[0].row, max(0, output.count - rows))
        y = mapped[0].row - yBase
        func visibleColumn(_ column: Int, pending: Bool) -> Int {
            column == newCols && pending ? newCols : min(column, newCols - 1)
        }
        x = visibleColumn(mapped[0].column, pending: cursorPending)
        savedX = visibleColumn(mapped[1].column, pending: savedPending)
        savedY = min(rows - 1, max(0, mapped[1].row - yBase))
        yDisp = followBottom ? yBase : min(yBase, mapped[2].row)
        cols = newCols; scrollTop = 0; scrollBottom = rows - 1
        marginRight = min(marginRight, newCols - 1); marginLeft = min(marginLeft, marginRight)
        if tabStops.count > newCols { tabStops.removeSubrange(newCols...) }
        else { tabStops.append(contentsOf: repeatElement(false, count: newCols - tabStops.count)) }
        ptyResizeState.rows = protectedRows
        ptyResizeState.cursor = .init(line: lines[yBase + y], generation: lines[yBase + y].contentGeneration,
            column: mapped[0].column, pendingWrap: cursorPending, displayedColumn: x)
        ptyResizeState.saved = .init(line: lines[yBase + savedY], generation: lines[yBase + savedY].contentGeneration,
            column: mapped[1].column, pendingWrap: savedPending, displayedColumn: savedX)
        recalculateLinesWithImagesCount()
    }
}
