import Testing
@testable import SwiftTerm

struct CursorReflowTests {
    private func logicalText(_ terminal: Terminal) -> [String] {
        let buffer = terminal.buffer
        var result: [String] = []
        for row in 0..<buffer.lines.count {
            let text = buffer.translateBufferLineToString(lineIndex: row, trimRight: true,
                skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) })
                .replacingOccurrences(of: "\u{0}", with: " ")
            if buffer.lines[row].isWrapped, !result.isEmpty { result[result.count - 1] += text }
            else { result.append(text) }
        }
        while result.last == "" { result.removeLast() }
        return result
    }
    @Test func promptAndDraftSurviveRepeatedNarrowing() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(cols: 80, rows: 24, scrollback: 100)
        let prompt = "root@server-Precision-Tower-3620:~# "
        terminal.feed(text: prompt + "\r\n" + prompt + "echo hello")
        let before = logicalText(terminal), x = terminal.buffer.x, y = terminal.buffer.y
        for width in [28, 40, 12, 80, 30, 80] { terminal.resize(cols: width, rows: 24) }
        #expect(logicalText(terminal) == before)
        #expect(terminal.buffer.x == x && terminal.buffer.y == y)
        terminal.feed(text: "!")
        #expect(logicalText(terminal).last == prompt + "echo hello!")
    }
    @Test func cursorInMiddleAndSavedCursorFollowTheirOwnText() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(cols: 80, rows: 24, scrollback: 100)
        terminal.feed(text: "abcdefghijklmnopqrstuvwx\u{1b}7\u{1b}[12D")
        for width in [10, 17, 80] { terminal.resize(cols: width, rows: 24) }
        #expect(terminal.buffer.x == 12 && terminal.buffer.y == 0)
        terminal.feed(text: "X\u{1b}8!")
        #expect(logicalText(terminal) == ["abcdefghijklXnopqrstuvwx!"])
    }
    @Test func wideCharactersAndCombiningMarksStayIntact() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(cols: 40, rows: 10, scrollback: 100)
        terminal.feed(text: "中文路径/日志/😀/cafe\u{301} > echo 你好")
        let before = logicalText(terminal), x = terminal.buffer.x
        for width in [9, 6, 21, 40] { terminal.resize(cols: width, rows: 10) }
        #expect(logicalText(terminal) == before)
        #expect(terminal.buffer.x == x)
    }
    @Test func pendingWrapAndBlankCursorColumnsArePreserved() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(cols: 12, rows: 10, scrollback: 100)
        terminal.feed(text: "abcdefghijkl")
        terminal.resize(cols: 6, rows: 10)
        #expect(terminal.buffer.x == 6)
        terminal.resize(cols: 12, rows: 10)
        #expect(terminal.buffer.x == 12)
        terminal.feed(text: "M")
        #expect(logicalText(terminal) == ["abcdefghijklM"])
        terminal.feed(text: "\r\n\u{1b}[11G")
        terminal.resize(cols: 6, rows: 10); terminal.resize(cols: 12, rows: 10)
        #expect(terminal.buffer.x == 10)
    }
    @Test func cursorAtBottomAndScrolledViewportRemainValid() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(cols: 60, rows: 5, scrollback: 100)
        for i in 0..<20 { terminal.feed(text: "history-\(i)-abcdefghijklmnop\r\n") }
        terminal.feed(text: "root@long-host-name:~# draft")
        terminal.buffer.yDisp = max(0, terminal.buffer.yBase - 5)
        for width in [10, 30, 60] { terminal.resize(cols: width, rows: 5) }
        #expect(logicalText(terminal).last == "root@long-host-name:~# draft")
        #expect(terminal.buffer.y >= 0 && terminal.buffer.y < 5)
        #expect(terminal.buffer.yDisp < terminal.buffer.yBase)
    }
    @Test func alternateScreenReturnsToSavedReflowedPrompt() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(cols: 60, rows: 10, scrollback: 100)
        terminal.feed(text: "root@long-host-name:~# draft\u{1b}[?1049hALT")
        terminal.resize(cols: 12, rows: 10)
        terminal.feed(text: "\u{1b}[?1049l")
        terminal.resize(cols: 60, rows: 10)
        #expect(logicalText(terminal) == ["root@long-host-name:~# draft"])
        terminal.feed(text: "!")
        #expect(logicalText(terminal).last == "root@long-host-name:~# draft!")
    }
    @Test func contentBelowCursorIsNotDiscarded() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(cols: 40, rows: 6, scrollback: 100)
        terminal.feed(text: (0..<6).map { "line-\($0)-abcdefghijklmnopqrstuv" }.joined(separator: "\r\n"))
        terminal.feed(text: "\u{1b}[1;8H")
        let before = logicalText(terminal)
        terminal.resize(cols: 10, rows: 6); terminal.resize(cols: 40, rows: 6)
        #expect(logicalText(terminal) == before)
        #expect(terminal.buffer.x == 7)
    }
    @Test func manyWidthsPreserveAnEditableUnicodeParagraph() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(cols: 80, rows: 12, scrollback: 100)
        terminal.feed(text: String(repeating: "abcd中文😀", count: 15))
        let before = logicalText(terminal)
        for index in 0..<60 { terminal.resize(cols: 6 + (index * 17) % 73, rows: 12) }
        terminal.resize(cols: 80, rows: 12)
        #expect(logicalText(terminal) == before)
        terminal.feed(text: "!")
        #expect(logicalText(terminal).last == before.last! + "!")
    }
}
