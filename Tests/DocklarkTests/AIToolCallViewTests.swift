import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AIToolCallViewTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func fixture() -> AIMessage {
        var message = AIMessage(role: .assistant, text: "", status: .streaming,
            target: .init(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture@entry:22"))
        let call = AIToolCall(id: "call-pwd", name: "run_readonly_command", arguments: #"{"command":"pwd"}"#)
        message.toolRecord = AIToolRecord(name: call.name, command: "pwd", directory: "/tmp", state: "等待执行").recording(call)
        return message
    }
    func testReceiptStateUpdateKeepsExpandedCardAndTextSelection() throws {
        _ = NSApplication.shared
        var message = fixture()
        let row = AIMessageRow(message: message, stage: { _, _ in XCTFail("仅展开，不填入命令") }, save: { _ in }, execute: { _, _ in XCTFail("仅展开，不执行") })
        let card = try XCTUnwrap(descendants(row).compactMap { $0 as? AIToolCallView }.first)
        XCTAssertFalse(card.isExpanded)
        let toggle = try XCTUnwrap(descendants(card).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.Tool.run_readonly_command" })
        XCTAssertEqual(toggle.title, "$ pwd"); toggle.performClick(nil)
        XCTAssertTrue(card.isExpanded)
        let parameters = try XCTUnwrap(descendants(card).compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue == "Docklark.AI.ToolArguments.run_readonly_command" })
        let output = try XCTUnwrap(descendants(card).compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue == "Docklark.AI.ToolOutput.run_readonly_command" })
        parameters.setSelectedRange(NSRange(location: 5, length: 4))
        message.toolRecord?.state = "执行中"; row.update(message)
        message.toolRecord?.state = "完成 · exit 0 · 当前终端"; message.toolRecord?.output = "/tmp\n"; message.status = .complete
        message.toolRecord?.exitCode = 0; message.toolRecord?.actualTarget = "actual@host"
        message.toolRecord?.executedCommand = "cd '/tmp' || exit 66\npwd"; row.update(message)
        XCTAssertTrue(descendants(row).contains { $0 === card }); XCTAssertTrue(card.isExpanded)
        XCTAssertTrue(descendants(row).contains { $0 === parameters }); XCTAssertTrue(descendants(row).contains { $0 === output })
        XCTAssertEqual(parameters.selectedRange(), NSRange(location: 5, length: 4)); XCTAssertEqual(output.string, "/tmp\n")
        XCTAssertTrue(parameters.string.contains("executedCommand")); XCTAssertFalse(parameters.string.contains("call-pwd"))
        toggle.performClick(nil); XCTAssertFalse(card.isExpanded); toggle.performClick(nil); XCTAssertTrue(card.isExpanded)
        XCTAssertTrue(descendants(row).contains { $0 === output })
    }
    func testLongDetailsHaveHorizontalLaneNoVerticalCapAndForwardWheelInBothThemes() async throws {
        _ = NSApplication.shared
        var message = fixture(); message.status = .complete
        message.toolRecord?.command = AIToolPolicy.environmentPrefix + "df -Pk"; message.toolRecord?.name = "get_disk_usage"
        message.toolRecord?.output = (0..<199).map { "\($0)  " + String(repeating: "metadata ", count: 24) }.joined(separator: "\n") + "\nLAST_LINE"
        message.toolRecord?.state = "完成 · exit 0 · 当前终端"; message.toolRecord?.outputTruncated = true
        let row = AIMessageRow(message: message, stage: { _, _ in }, save: { _ in }, execute: { _, _ in })
        let outer = ToolWheelRecorder(); outer.hasVerticalScroller = true
        let document = ToolDocumentStack(views: [row]); document.orientation = .vertical; outer.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false; document.widthAnchor.constraint(equalTo: outer.contentView.widthAnchor).isActive = true
        row.widthAnchor.constraint(equalTo: document.widthAnchor).isActive = true
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 400, height: 720), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; pin(outer, to: window.contentView!); window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let card = try XCTUnwrap(descendants(row).compactMap { $0 as? AIToolCallView }.first); card.toggleDetails()
        for (width, theme) in [(360.0, NSAppearance.Name.aqua), (540.0, .darkAqua)] {
            window.appearance = NSAppearance(named: theme); window.setContentSize(NSSize(width: width, height: 720))
            for _ in 0..<4 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            let output = try XCTUnwrap(descendants(card).compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue == "Docklark.AI.ToolOutput.get_disk_usage" })
            let scroll = try XCTUnwrap(output.enclosingScrollView)
            XCTAssertFalse(scroll.hasVerticalScroller); XCTAssertTrue(scroll.hasHorizontalScroller)
            XCTAssertGreaterThan(scroll.frame.height, 2000); XCTAssertGreaterThan(output.frame.width, scroll.contentSize.width)
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -80, wheel2: 0, wheel3: 0))
            output.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg))); XCTAssertGreaterThan(outer.events, 0)
            XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 0.5)
            output.layoutManager?.ensureLayout(for: output.textContainer!)
            let glyphs = output.layoutManager!.glyphRange(forCharacterRange: NSRange(location: output.string.utf16.count - 9, length: 9), actualCharacterRange: nil)
            let last = output.layoutManager!.boundingRect(forGlyphRange: glyphs, in: output.textContainer!)
            XCTAssertLessThanOrEqual(last.maxY + output.textContainerInset.height + 14, scroll.contentSize.height + 0.5)
            let title = try XCTUnwrap(descendants(card).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.Tool.get_disk_usage" })
            XCTAssertEqual(title.title, "$ df -Pk"); XCTAssertFalse(card.hasAmbiguousLayout)
        }
    }
    func testEachReceiptExpandsIndependentlyAndFailureDetailsAreTruthful() throws {
        _ = NSApplication.shared
        var failed = fixture(); failed.status = .failed; failed.toolRecord?.state = "失败 · exit 1 · 当前终端"
        failed.toolRecord?.exitCode = 1; failed.toolRecord?.output = "command failed\n"; failed.toolRecord?.startedAt = Date(timeIntervalSince1970: 1); failed.toolRecord?.finishedAt = Date(timeIntervalSince1970: 1.25)
        let first = AIToolCallView(), second = AIToolCallView(); first.update(failed.toolRecord!, message: failed); second.update(fixture().toolRecord!, message: fixture())
        first.toggleDetails(); XCTAssertTrue(first.isExpanded); XCTAssertFalse(second.isExpanded)
        let labels = descendants(first).compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: "\n")
        XCTAssertTrue(labels.contains("退出码：1")); XCTAssertTrue(labels.contains("耗时：0.25 秒"))
        XCTAssertFalse(labels.contains("执行完成，无文本输出"))
        var cancelled = fixture(); cancelled.toolRecord?.state = "已取消 · 未执行"; second.update(cancelled.toolRecord!, message: cancelled); second.toggleDetails()
        let output = try XCTUnwrap(descendants(second).compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue.hasPrefix("Docklark.AI.ToolOutput.") == true })
        XCTAssertEqual(output.string, "此操作未执行。")
    }
    func testOpeningReceiptPausesAutomaticFollowingAndKeepsItsHeaderInPlace() async throws {
        _ = NSApplication.shared
        let message = fixture(), card = AIToolCallView(); card.update(message.toolRecord!, message: message)
        let scroll = AIConversationScrollView(); scroll.hasVerticalScroller = true
        let document = ToolDocumentStack(views: [card]); document.orientation = .vertical; document.alignment = .leading
        scroll.documentView = document; document.translatesAutoresizingMaskIntoConstraints = false
        document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        card.widthAnchor.constraint(equalTo: document.widthAnchor).isActive = true
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 440, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; pin(scroll, to: window.contentView!); window.makeKeyAndOrderFront(nil)
        defer { scroll.stopAnimation(); window.close() }
        window.contentView?.layoutSubtreeIfNeeded(); scroll.returnToLatest(animated: false)
        let origin = scroll.contentView.bounds.minY
        card.toggleDetails()
        for _ in 0..<4 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(scroll.followsLatest)
        XCTAssertEqual(scroll.contentView.bounds.minY, origin, accuracy: 0.5, "展开详情不能触发自动跟随而把刚打开的内容推走")
    }
}

@MainActor
private final class ToolWheelRecorder: NSScrollView {
    var events = 0
    override func scrollWheel(with event: NSEvent) { events += 1; super.scrollWheel(with: event) }
}
