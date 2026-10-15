import Testing
@testable import SwiftTerm

struct PTYCursorResizeTests {
    private func terminal(cols: Int = 80, rows: Int = 24) -> Terminal {
        Terminal(delegate: TerminalTestDelegate(), options: TerminalOptions(cols: cols, rows: rows,
            scrollback: 1000, reflowCursorLine: false))
    }
    private func logicalLines(_ t: Terminal) -> [String] {
        let b = t.buffer
        var result: [String] = []
        for row in 0..<b.lines.count {
            let text = b.translateBufferLineToString(lineIndex: row, trimRight: true,
                skipNullCellsFollowingWide: true, characterProvider: { t.getCharacter(for: $0) })
                .replacingOccurrences(of: "\u{0}", with: " ")
            if b.lines[row].isWrapped, !result.isEmpty { result[result.count - 1] += text }
            else { result.append(text) }
        }
        while result.last == "" { result.removeLast() }
        return result
    }
    @Test func currentRowAndSavedCursorRestoreWithoutHostOutput() {
        let t = terminal()
        let prompt = "root@long-host-Precision-Tower-3620:~# "
        t.feed(text: prompt + "\u{1b}7")
        let x = t.buffer.x, original = logicalLines(t)
        for width in [28, 12, 40, 80] { t.resize(cols: width, rows: 24) }
        #expect(logicalLines(t) == original)
        #expect(t.buffer.x == x && t.buffer.savedX == x && t.buffer.y == 0)
        t.feed(text: "!"); #expect(logicalLines(t).last == prompt + "!")
    }
    @Test func redrawDiscardsHiddenTailButSGRDoesNot() {
        let t = terminal()
        t.feed(text: "abcdefghijklmnopqrstuvwxyz0123456789")
        t.resize(cols: 10, rows: 24); t.feed(text: "\u{1b}[31m"); t.resize(cols: 80, rows: 24)
        #expect(logicalLines(t) == ["abcdefghijklmnopqrstuvwxyz0123456789"])
        t.resize(cols: 10, rows: 24); t.feed(text: "\r\u{1b}[Knew> ")
        t.resize(cols: 80, rows: 24)
        #expect(logicalLines(t) == ["new> "])
        #expect(t.buffer.x == 5)
    }
    @Test func promptMetadataDoesNotDiscardRetainedText() {
        let t = terminal()
        let prompt = "root@long-host-Precision-Tower-3620:~# "
        t.feed(text: "\u{1b}]133;A\u{7}" + prompt)
        t.resize(cols: 10, rows: 24)
        t.feed(text: "\u{1b}]133;B\u{7}\u{1b}]133;A;k=r\u{7}")
        t.resize(cols: 80, rows: 24)
        #expect(logicalLines(t) == [prompt])
    }
    @Test func retainedParagraphBecomesHistoryUsingOriginalColumnWidths() {
        let t = terminal(cols: 90)
        let text = String(repeating: "x", count: 109)
        t.feed(text: text); t.resize(cols: 45, rows: 24)
        t.feed(text: "!\r\nnext> ")
        #expect(logicalLines(t) == [text + "!", "next> "])
        t.resize(cols: 90, rows: 24)
        #expect(logicalLines(t) == [text + "!", "next> "])
    }
    @Test func historyReflowsWhileCursorParagraphKeepsItsPhysicalRows() {
        let t = terminal()
        let prompt = "[root@lab-dashboard-test ~ 09:49:26]# "
        t.feed(text: prompt + "\r\n" + prompt)
        let current = t.buffer.lines[t.buffer.yBase + t.buffer.y]
        t.resize(cols: 20, rows: 24)
        #expect(t.buffer.lines[0].isWrapped == false)
        #expect(t.buffer.lines[1].isWrapped)
        #expect(t.buffer.lines[t.buffer.yBase + t.buffer.y] === current)
        #expect(t.buffer.y == 2)
        t.resize(cols: 80, rows: 24)
        #expect(logicalLines(t) == [prompt, prompt])
        #expect(t.buffer.y == 1)
    }
    @Test func wideContentSurvivesRetirementAndRepeatedResize() {
        let t = terminal(cols: 40)
        let text = String(repeating: "日志😀abc", count: 12)
        t.feed(text: text)
        for width in [8, 12, 6, 40] { t.resize(cols: width, rows: 24) }
        #expect(logicalLines(t) == [text])
        t.resize(cols: 8, rows: 24); t.feed(text: "\r\nready> ")
        t.resize(cols: 40, rows: 24)
        #expect(logicalLines(t) == [text, "ready> "])
    }
    @Test func pendingWrapAndAlternateScreenDoNotReviveOldInput() {
        let t = terminal(cols: 12)
        t.feed(text: "abcdefghijkl")
        t.resize(cols: 6, rows: 24); t.resize(cols: 12, rows: 24)
        #expect(t.buffer.x == 12)
        t.feed(text: "M\u{1b}[?1049hALT")
        t.resize(cols: 8, rows: 24); t.feed(text: "\u{1b}[?1049l")
        t.resize(cols: 12, rows: 24)
        #expect(logicalLines(t) == ["abcdefghijklM"])
    }
    @Test func scrollbackResizeKeepsBlankRowsBelowTheCursor() {
        let t = terminal(cols: 80, rows: 6)
        for _ in 0..<60 { t.feed(text: "history\r\n") }
        t.feed(text: "\u{1b}[2A\r\u{1b}[J\u{1b}[6G")
        let row = t.buffer.y
        #expect(t.buffer.yBase > 0 && row == 3)
        for width in [40, 30, 80] { t.resize(cols: width, rows: 6) }
        #expect(t.buffer.y == row && t.buffer.x == 5)
    }
}
