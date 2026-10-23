import Foundation
import XCTest
@testable import SessionCore

final class CommandEditingSupportTests: XCTestCase {
    func testHistoryDeduplicatesTargetsAndBoundsMemory() {
        var history = CommandHistory(limit: 3, maximumBytes: 20)
        history.record("one", targets: ["b", "a", "a"], at: Date(timeIntervalSince1970: 1))
        let id = history.entries[0].id
        history.record("two", targets: ["b"], at: Date(timeIntervalSince1970: 2))
        history.record("one", targets: ["a", "b"], at: Date(timeIntervalSince1970: 3))
        XCTAssertEqual(history.entries.count, 2); XCTAssertEqual(history.entries[0].id, id)
        XCTAssertEqual(history.entries[0].targets, ["a", "b"])
        XCTAssertEqual(history.matching("b").count, 2)
        history.record(String(repeating: "x", count: 19), targets: ["c"])
        XCTAssertEqual(history.entries.count, 1)
        history.clear(); XCTAssertTrue(history.entries.isEmpty)
    }
    func testHistoryExcludesOptOutLeadingSpaceControlsAndOversizedInput() {
        var history = CommandHistory()
        for text in ["", "  ", " private", "bad\u{1B}", String(repeating: "x", count: 65537)] { history.record(text, targets: []) }
        history.record("secret", targets: [], allowed: false)
        XCTAssertTrue(history.entries.isEmpty)
        history.record("echo 中文\necho ok", targets: ["test"])
        XCTAssertEqual(history.entries.first?.text, "echo 中文\necho ok")
    }
    func testPathCompletionTracksUTF16QuotesAndEscapesWithoutEvaluatingShell() throws {
        for (draft, token) in [("cat '目录/配置 文", "目录/配置 文"), ("cat \"😀/a b\"", "😀/a b"), ("cat /tmp/a\\ b", "/tmp/a b"), ("cat ", "")] {
            let context = try XCTUnwrap(ShellPathCompletionContext.parse(draft, selection: NSRange(location: draft.utf16.count, length: 0)))
            XCTAssertEqual(context.token, token)
            XCTAssertEqual((draft as NSString).replacingCharacters(in: context.range, with: "PATH"), "cat PATH")
        }
        for draft in ["cat $HOME/x", "cat $(bad)", "cat `bad`", "cat path\\"] {
            XCTAssertNil(ShellPathCompletionContext.parse(draft, selection: NSRange(location: draft.utf16.count, length: 0)))
        }
        XCTAssertNil(ShellPathCompletionContext.parse("cat /tmp/file", selection: NSRange(location: 6, length: 0)))
        let quoted = "cat '/tmp/a$(literal)/'"
        XCTAssertEqual(ShellPathCompletionContext.parse(quoted, selection: NSRange(location: quoted.utf16.count, length: 0))?.token, "/tmp/a$(literal)/")
        let backslash = #"cat "/tmp/a\q""#
        XCTAssertEqual(ShellPathCompletionContext.parse(backslash, selection: NSRange(location: backslash.utf16.count, length: 0))?.token, #"/tmp/a\q"#)
        let (directory, prefix) = try ShellPathCompletionContext.directoryAndPrefix("../config/a", base: "/srv/app")
        XCTAssertEqual(directory, "/srv/app/../config/"); XCTAssertEqual(prefix, "a")
        XCTAssertEqual(try ShellPathCompletionContext.directoryAndPrefix("~/", base: "/elsewhere").0, ".")
    }
    func testRemoteNamesAreQuotedAsDataAndControlOrByteNamesAreExcluded() throws {
        let entry = SFTPEntry(name: "a' $(touch x).txt", attributes: .init(permissions: 0o100600))
        XCTAssertEqual(ShellPathCompletionContext.replacement(directory: "/srv", entry: entry), ShellArgument.quote("/srv/a' $(touch x).txt"))
        XCTAssertNil(ShellPathCompletionContext.replacement(directory: "/srv", entry: .init(name: "a\nb", attributes: .init())))
        XCTAssertNil(ShellPathCompletionContext.replacement(directory: "/srv", entry: .init(rawName: SFTPName(rawBytes: Data([255])), attributes: .init())))
        XCTAssertNil(ShellPathCompletionContext.replacement(directory: SFTPRemotePath("/bad\npath"), entry: .init(name: "ok", attributes: .init())))
    }
    func testLogicalLineIndexIncludesTrailingLineAndUnicodeOffsets() {
        XCTAssertEqual(TextLineIndex("").starts, [0])
        let index = TextLineIndex("😀\r\n中文\rnext\n")
        XCTAssertEqual(index.starts, [0, 4, 7, 12])
        XCTAssertEqual(index.line(at: 5), 2)
        XCTAssertEqual(index.range(of: 4), NSRange(location: 12, length: 0))
        XCTAssertNil(index.range(of: 0)); XCTAssertNil(index.range(of: 5))
    }
    func testDiffShowsSeparateEditsAndBoundsLargePreview() {
        let diff = TextDifference.make(original: "a\nb\nc\nd\n", edited: "a\nB\nc\nD\n")
        XCTAssertEqual(diff.additions, 2); XCTAssertEqual(diff.removals, 2)
        XCTAssertEqual(diff.lines.filter { $0.kind == .context }.map(\.text), ["a", "c", ""])
        XCTAssertFalse(diff.isTruncated); XCTAssertFalse(diff.isCoarse)
        let large = TextDifference.make(original: Array(repeating: "a", count: 3000).joined(separator: "\n"), edited: Array(repeating: "b", count: 3000).joined(separator: "\n"))
        XCTAssertEqual(large.additions, 3000); XCTAssertEqual(large.removals, 3000)
        XCTAssertTrue(large.isCoarse); XCTAssertTrue(large.isTruncated); XCTAssertEqual(large.lines.count, 600)
        let newline = TextDifference.make(original: "a\n", edited: "a")
        XCTAssertEqual(newline.removals, 1)
    }
}
