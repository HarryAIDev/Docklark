import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class TerminalPasteConfirmationTests: XCTestCase {
    private func present(_ text: String) -> NSAlert {
        _ = NSApplication.shared
        let alert = TerminalPasteConfirmation.makeAlert(text, sessionLabel: "离线预览 / Offline preview")
        alert.layout()
        alert.window.contentView?.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in alert.window.orderOut(nil) }
        return alert
    }

    private func assertFinalCharacterIsVisible(_ preview: NSTextView, file: StaticString = #filePath, line: UInt = #line) throws {
        let range = NSRange(location: (preview.string as NSString).length - 1, length: 1)
        let layout = try XCTUnwrap(preview.layoutManager), container = try XCTUnwrap(preview.textContainer)
        layout.ensureLayout(for: container)
        preview.scrollRangeToVisible(range)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            .offsetBy(dx: preview.textContainerOrigin.x, dy: preview.textContainerOrigin.y)
        XCTAssertTrue(preview.visibleRect.contains(rect), "The final pasted character must be reachable", file: file, line: line)
    }

    func testMouseWheelScrollsCompletePreviewWhilePromptAndButtonsStayFixed() async throws {
        let payload = (1...120).map { "printf '第 \($0) 行 / line \($0): https://example.invalid/files/sample-\($0).csv'" }
            .joined(separator: "\n") + "\nEND_OF_PASTE · 最后一行"
        let alert = present(payload)
        let scroll = try XCTUnwrap(alert.accessoryView as? NSScrollView)
        let preview = try XCTUnwrap(scroll.documentView as? NSTextView)
        alert.window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(preview.string, payload)
        XCTAssertFalse(preview.isEditable); XCTAssertTrue(preview.isSelectable)
        XCTAssertTrue(scroll.hasVerticalScroller); XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertGreaterThan(preview.bounds.height, scroll.contentSize.height)
        XCTAssertEqual(preview.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 0, accuracy: 1)
        XCTAssertFalse(alert.informativeText.contains("printf"))
        XCTAssertFalse(alert.informativeText.contains("%1$@"))
        XCTAssertEqual(alert.buttons.map(\.title), [L10n.text("docklark_terminal_view.paste"), L10n.text("common.cancel")])
        let windowFrame = alert.window.frame, previewFrame = scroll.frame, buttonFrames = alert.buttons.map(\.frame)
        try await capture(alert, name: "top")

        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -6, wheel2: 0, wheel3: 0))
        cg.flags = []
        preview.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
        try assertFinalCharacterIsVisible(preview)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, scroll.contentSize.height)
        XCTAssertEqual(alert.window.frame, windowFrame)
        XCTAssertEqual(scroll.frame, previewFrame); XCTAssertEqual(alert.buttons.map(\.frame), buttonFrames)
        XCTAssertEqual(preview.string, payload)
        try await capture(alert, name: "bottom")
    }

    func testLongLinesWrapWithoutLosingUnicodeTabsOrMixedNewlines() throws {
        let payload = "\t中文🙂 " + String(repeating: "https://example.invalid/long-path/", count: 90)
            + "\r\n第二行\tvalue\r第三行\nEND"
        let alert = present(payload)
        let scroll = try XCTUnwrap(alert.accessoryView as? NSScrollView)
        let preview = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertEqual(preview.string, payload)
        XCTAssertLessThanOrEqual(preview.frame.width, scroll.contentSize.width + 1)
        XCTAssertGreaterThan(preview.bounds.height, scroll.contentSize.height)
        try assertFinalCharacterIsVisible(preview)
        XCTAssertEqual(scroll.contentView.bounds.origin.x, 0, accuracy: 1)
    }

    func testMaximumAcceptedPayloadCanBeReviewedThroughItsLastCharacter() throws {
        let payload = String(repeating: "0123456789 abcdefghijklmnopqrst\n", count: 2047) + String(repeating: "Z", count: 32)
        XCTAssertEqual(payload.utf8.count, 65536)
        XCTAssertTrue(try TerminalPastePolicy.needsConfirmation(payload))
        let alert = present(payload)
        let scroll = try XCTUnwrap(alert.accessoryView as? NSScrollView)
        let preview = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertEqual(preview.string, payload)
        try assertFinalCharacterIsVisible(preview)
    }

    private func capture(_ alert: NSAlert, name: String) async throws {
        guard let path = UITestEvidence.directory, let view = alert.window.contentView else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            alert.window.appearance = NSAppearance(named: appearance)
            alert.window.makeKeyAndOrderFront(nil)
            view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l\(alert.window.windowNumber)",
                directory.appendingPathComponent("paste-preview-\(name)-\(suffix)-\(L10n.language.rawValue).png").path]
            try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
    }
}
