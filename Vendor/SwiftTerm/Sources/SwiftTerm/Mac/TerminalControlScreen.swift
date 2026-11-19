#if os(macOS)
import Foundation

/// Live PTY coordinates, independent of the user's scrollback viewport.
public struct TerminalControlScreen: Codable, Sendable {
    public struct StyleRun: Codable, Sendable {
        public let row, column, length: Int
        public let sgr: String
    }

    public let columns, rows, cursorColumn, cursorRow, firstRow: Int
    public let alternate, truncated: Bool
    public let lines: [String]
    public let styles: [StyleRun]
}

extension TerminalView {
    public func liveControlScreen() -> TerminalControlScreen {
        withTerminal { terminal in
            let buffer = terminal.buffer
            let columns = min(terminal.cols, 512)
            let rows = min(terminal.rows, 16384 / max(1, columns))
            let first = min(max(0, buffer.y - rows + 1), max(0, terminal.rows - rows))
            var truncated = columns < terminal.cols || rows < terminal.rows
            var lines: [String] = [], styles: [TerminalControlScreen.StyleRun] = []
            var remainingTextBytes = 64 * 1024
            for row in first..<(first + rows) {
                let index = buffer.yBase + row
                guard index < buffer.lines.count else { lines.append(""); continue }
                let line = buffer.lines[index]
                var text = "", start = 0
                var previous = Attribute.empty
                func finishStyle(at end: Int) {
                    guard previous != .empty, start < end else { return }
                    if styles.count < 1024 {
                        styles.append(.init(row: row, column: start, length: end - start, sgr: previous.toSgr()))
                    } else { truncated = true }
                }
                for column in 0..<columns {
                    let cell = line[column]
                    if cell.attribute != previous {
                        finishStyle(at: column)
                        start = column; previous = cell.attribute
                    }
                    guard cell.width != 0 else { continue }
                    let value = cell.attribute.style.contains(.invisible) ? String(repeating: " ", count: Int(cell.width)) : terminal.getText(for: cell)
                    let glyph = value.isEmpty || value == "\0" ? " " : value
                    if glyph.utf8.count <= remainingTextBytes {
                        text += glyph; remainingTextBytes -= glyph.utf8.count
                    } else { truncated = true }
                }
                finishStyle(at: columns)
                while text.last == " " { text.removeLast() }
                lines.append(text)
            }
            return TerminalControlScreen(columns: terminal.cols, rows: terminal.rows, cursorColumn: buffer.x,
                cursorRow: buffer.y, firstRow: first, alternate: terminal.isCurrentBufferAlternate,
                truncated: truncated, lines: lines, styles: styles)
        }
    }

    /// Encode a named key with the same negotiated keyboard and cursor modes as native input.
    public func controlKeyBytes(_ name: String) -> [UInt8]? {
        let keys: [String: KittyFunctionalKey] = ["up": .up, "down": .down, "left": .left, "right": .right,
            "escape": .escape, "enter": .enter, "tab": .tab, "backspace": .backspace, "delete": .delete,
            "home": .home, "end": .end, "pageup": .pageUp, "pagedown": .pageDown]
        let normalized = name.lowercased()
        let key: KittyKey, modifiers: KittyKeyboardModifiers
        if let functional = keys[normalized] {
            key = .functional(functional); modifiers = []
        } else if normalized.hasPrefix("ctrl-"), normalized.utf8.count == 6,
                  let byte = normalized.utf8.last, (97...122).contains(byte) {
            key = .unicode(UInt32(byte)); modifiers = .ctrl
        } else { return nil }
        return withTerminal { terminal in
            let encoder = KittyKeyboardEncoder(flags: terminal.keyboardEnhancementFlags, applicationCursor: terminal.applicationCursor,
                applicationKeypad: terminal.applicationKeypad, backspaceSendsControlH: backspaceSendsControlH)
            var event = KittyKeyEvent(key: key, modifiers: modifiers, eventType: .press)
            guard var bytes = encoder.encode(event) else { return nil }
            if terminal.keyboardEnhancementFlags.contains(.reportEvents) {
                event.eventType = .release
                bytes += encoder.encode(event) ?? []
            }
            return bytes
        }
    }
}
#endif
