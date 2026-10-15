import AppKit
import SwiftTerm
import XCTest
@testable import XShellMac

@MainActor
private final class CompatibilitySink: TerminalViewDelegate {
    var bytes: [UInt8] = []
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes += data }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
}

@MainActor
final class TerminalCompatibilityTests: XCTestCase {
    private func fixture() -> (DocklarkTerminalView, CompatibilitySink, DocklarkWindow) {
        _ = NSApplication.shared
        let view = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let sink = CompatibilitySink(); view.terminalDelegate = sink
        let window = DocklarkWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view; window.makeFirstResponder(view)
        return (view, sink, window)
    }
    private func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], repeatKey: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: repeatKey, keyCode: code)!
    }
    private func function(_ scalar: Int) -> String { String(UnicodeScalar(scalar)!) }
    private func dispatch(_ event: NSEvent, view: DocklarkTerminalView, window: DocklarkWindow) {
        if !window.routeShortcut(event, isKeyWindow: true) { view.keyDown(with: event) }
    }

    func testHomeEndPhysicalFnAndCommandBindingsInBothCursorModes() async throws {
        let (view, sink, window) = fixture(); defer { window.close() }
        for application in [false, true] {
            view.feed(text: application ? "\u{1b}[?1h" : "\u{1b}[?1l")
            try await Task.sleep(for: .milliseconds(60))
            let prefix = application ? "\u{1b}O" : "\u{1b}["
            for (scalar, code, flags, suffix) in [
                (NSHomeFunctionKey, UInt16(115), NSEvent.ModifierFlags([.numericPad, .function]), "H"),
                (NSEndFunctionKey, 119, [.numericPad, .function], "F"),
                (NSHomeFunctionKey, 123, [.function], "H"),
                (NSEndFunctionKey, 124, [.function], "F"),
                (NSLeftArrowFunctionKey, 123, [.command], "H"),
                (NSRightArrowFunctionKey, 124, [.command], "F")
            ] {
                for repeated in [false, true] {
                    sink.bytes = []
                    dispatch(key(function(scalar), code, flags, repeatKey: repeated), view: view, window: window)
                    XCTAssertEqual(sink.bytes, Array((prefix + suffix).utf8), "code=\(code) flags=\(flags)")
                }
            }
        }
    }

    func testEditingFunctionAndControlKeysKeepTerminalEncoding() async throws {
        let (view, sink, window) = fixture(); defer { window.close() }
        var cases: [(String, UInt16, NSEvent.ModifierFlags, String)] = [
            ("\r", 36, [], "\r"), ("\t", 48, [], "\t"), ("\u{19}", 48, .shift, "\u{1b}[Z"),
            ("\u{7f}", 51, [], "\u{7f}"), ("\u{1b}", 53, [], "\u{1b}"),
            (function(NSInsertFunctionKey), 114, .function, "\u{1b}[2~"),
            (function(NSDeleteFunctionKey), 117, .function, "\u{1b}[3~"),
            (function(NSLeftArrowFunctionKey), 123, .control, "\u{1b}[1;5D"),
            (function(NSRightArrowFunctionKey), 124, .option, "\u{1b}[1;3C"),
            (function(NSHomeFunctionKey), 115, [.control, .shift], "\u{1b}[1;6H"),
            (function(NSEndFunctionKey), 119, .shift, "\u{1b}[1;2F"),
            (function(NSLeftArrowFunctionKey), 123, [.command, .shift], "\u{1b}[1;2H"),
            (function(NSRightArrowFunctionKey), 124, [.command, .shift], "\u{1b}[1;2F"),
            ("b", 11, .option, "\u{1b}b"), ("f", 3, .option, "\u{1b}f")
        ]
        for (code, scalar) in [(UInt16(0),1),(14,5),(2,4),(6,26),(37,12),(15,18),(13,23),(32,21),(40,11)] {
            let text = String(UnicodeScalar(scalar)!)
            cases.append((text, code, .control, text))
        }
        let codes: [UInt16] = [122,120,99,118,96,97,98,100,101,109,103,111]
        let sequences = ["OP","OQ","OR","OS","[15~","[17~","[18~","[19~","[20~","[21~","[23~","[24~"]
        for i in 0..<12 { cases.append((function(NSF1FunctionKey + i), codes[i], .function, "\u{1b}" + sequences[i])) }
        for (text, code, flags, expected) in cases {
            sink.bytes = []; dispatch(key(text, code, flags), view: view, window: window)
            XCTAssertEqual(sink.bytes, Array(expected.utf8), "code=\(code) flags=\(flags)")
        }
        for application in [false, true] {
            view.feed(text: application ? "\u{1b}[?1h" : "\u{1b}[?1l")
            try await Task.sleep(for: .milliseconds(60))
            for (scalar, code, letter) in [(NSUpArrowFunctionKey, UInt16(126), "A"),
                (NSDownArrowFunctionKey,125,"B"),(NSRightArrowFunctionKey,124,"C"),(NSLeftArrowFunctionKey,123,"D")] {
                sink.bytes = []; dispatch(key(function(scalar), code, [.function, .numericPad]), view: view, window: window)
                XCTAssertEqual(sink.bytes, Array(("\u{1b}" + (application ? "O" : "[") + letter).utf8))
            }
        }
    }

    func testAlternateScreenPagingAndReturnToPrimaryHistory() async throws {
        let (view, sink, window) = fixture(); defer { window.close() }
        view.feed(text: (0..<80).map { "history \($0)\r\n" }.joined())
        try await Task.sleep(for: .milliseconds(60))
        let original = view.getBufferAsData()
        view.feed(text: "\u{1b}[?1049h\u{1b}[?1l中文 alpha beta\r\n")
        try await Task.sleep(for: .milliseconds(60))
        for (scalar, code, expected) in [(NSPageUpFunctionKey, UInt16(116), "\u{1b}[5~"), (NSPageDownFunctionKey,121,"\u{1b}[6~")] {
            sink.bytes = []; dispatch(key(function(scalar), code, .function), view: view, window: window)
            XCTAssertEqual(sink.bytes, Array(expected.utf8))
        }
        view.feed(text: "\u{1b}[?1049l")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(view.getBufferAsData(), original)
        let bottom = view.terminalStateSnapshot().viewportRow
        sink.bytes = []; dispatch(key(function(NSPageUpFunctionKey), 116, .function), view: view, window: window)
        XCTAssertTrue(sink.bytes.isEmpty); XCTAssertLessThan(view.terminalStateSnapshot().viewportRow, bottom)
    }

    private func mouse(_ type: CGEventType, button: CGMouseButton, flags: CGEventFlags = []) -> NSEvent {
        let cg = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: 40, y: 40), mouseButton: button)!
        cg.flags = flags; return NSEvent(cgEvent: cg)!
    }
    func testIMECommitAndBracketedPasteKeepUnicodeAndNewlines() async throws {
        let (view, sink, window) = fixture(); defer { window.close() }
        view.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText()); XCTAssertTrue(sink.bytes.isEmpty)
        view.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(sink.bytes, Array("中文".utf8)); XCTAssertFalse(view.hasMarkedText())
        view.feed(text: "\u{1b}[?2004h")
        try await Task.sleep(for: .milliseconds(60))
        sink.bytes = []; view.pasteText("alpha 中文\nbeta")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[200~alpha 中文\nbeta\u{1b}[201~".utf8))
    }

    func testWheelAndMotionRespectShiftAndMouseMode() async throws {
        let (view, sink, window) = fixture(); defer { window.close() }
        view.feed(text: "\u{1b}[?1003h\u{1b}[?1006h\u{1b}[>1s")
        try await Task.sleep(for: .milliseconds(60))
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        cg.location = CGPoint(x: 20, y: 20)
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(String(decoding: sink.bytes, as: UTF8.self).hasPrefix("\u{1b}[<64;"))
        sink.bytes = []; cg.flags = .maskShift
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
        view.mouseMoved(with: mouse(.mouseMoved, button: .left, flags: .maskShift))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(sink.bytes.isEmpty)
    }
    func testAllMouseButtonsReportAndShiftKeepsLocalActions() async throws {
        let (view, sink, window) = fixture(); defer { window.close() }
        var menus = 0; view.onContextMenu = { _ in menus += 1 }
        // XTSHIFTESCAPE requests Shift capture; Docklark deliberately reserves Shift.
        view.feed(text: "\u{1b}[?1000h\u{1b}[?1006h\u{1b}[>1s")
        try await Task.sleep(for: .milliseconds(60))
        for (button, down, up, number) in [(CGMouseButton.left, CGEventType.leftMouseDown, CGEventType.leftMouseUp, 0),
            (.right,.rightMouseDown,.rightMouseUp,2),(.center,.otherMouseDown,.otherMouseUp,1)] {
            sink.bytes = []
            view.routeMouseDown(mouse(down, button: button))
            view.routeMouseContinuation(mouse(up, button: button, flags: .maskShift), release: true)
            try await Task.sleep(for: .milliseconds(30))
            let text = String(decoding: sink.bytes, as: UTF8.self)
            XCTAssertTrue(text.hasPrefix("\u{1b}[<\(number);"), text)
            XCTAssertTrue(text.contains("M\u{1b}[<\(number);"), text); XCTAssertTrue(text.hasSuffix("m"), text)
            XCTAssertTrue(view.mousePresses.isEmpty)
        }
        XCTAssertEqual(menus, 0)
        sink.bytes = []
        view.routeMouseDown(mouse(.rightMouseDown, button: .right, flags: .maskShift))
        view.routeMouseContinuation(mouse(.rightMouseUp, button: .right), release: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(menus, 1); XCTAssertTrue(sink.bytes.isEmpty)
        XCTAssertFalse(view.reportsMouseInput(for: mouse(.leftMouseDown, button: .left, flags: .maskShift)))
    }

    func testMouseDragOwnershipAndStaleConnectionRelease() async throws {
        let (view, sink, window) = fixture(); defer { window.close() }
        var generation = UUID(); view.inputTargetToken = { generation }
        view.feed(text: "\u{1b}[?1002h\u{1b}[?1006h")
        try await Task.sleep(for: .milliseconds(60))
        view.routeMouseDown(mouse(.rightMouseDown, button: .right))
        try await Task.sleep(for: .milliseconds(30))
        sink.bytes = []
        view.routeMouseContinuation(mouse(.rightMouseDragged, button: .right, flags: .maskShift), release: false)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(String(decoding: sink.bytes, as: UTF8.self).hasPrefix("\u{1b}[<34;"))
        generation = UUID(); sink.bytes = []
        view.routeMouseContinuation(mouse(.rightMouseUp, button: .right), release: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(sink.bytes.isEmpty); XCTAssertTrue(view.mousePresses.isEmpty)
        view.routeMouseDown(mouse(.rightMouseDown, button: .right))
        try await Task.sleep(for: .milliseconds(30))
        let editor = NSTextView(frame: .zero); view.addSubview(editor)
        window.makeFirstResponder(editor); window.makeFirstResponder(view)
        sink.bytes = []
        view.routeMouseContinuation(mouse(.rightMouseUp, button: .right), release: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(sink.bytes.isEmpty); XCTAssertTrue(view.mousePresses.isEmpty)
        // A local gesture stays local even if Shift is released while dragging.
        view.routeMouseDown(mouse(.leftMouseDown, button: .left, flags: .maskShift))
        view.routeMouseContinuation(mouse(.leftMouseDragged, button: .left), release: false)
        view.cancelMouseGestures() // Avoid changing the real clipboard in this test.
        view.routeMouseContinuation(mouse(.leftMouseUp, button: .left), release: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(sink.bytes.isEmpty)
    }
}
