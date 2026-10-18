import AppKit
import XCTest
import SwiftTerm
@testable import XShellMac

@MainActor
private final class InputSink: NSObject, TerminalViewDelegate {
    var bytes: [UInt8] = []
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes += data }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { [] }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor
private final class InputTestFlag { var value = false }

@MainActor
final class TerminalInputTests: XCTestCase {
    private func key(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = [], repeatKey: Bool = false,
                     timestamp: TimeInterval = 0, type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: timestamp, windowNumber: 0,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeatKey, keyCode: code)!
    }
    private func window(_ view: NSView) -> DocklarkWindow {
        _ = NSApplication.shared
        let window = DocklarkWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view; window.makeFirstResponder(view)
        return window
    }
    func testControlCProducesOneInterruptAndRespectsFocus() async throws {
        let terminal = DocklarkTerminalView(frame: .zero), sink = InputSink(), window = window(terminal)
        defer { window.close() }; terminal.terminalDelegate = sink
        let event = key("\u{03}", code: 8, flags: .control)
        terminal.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(window.routeShortcut(event, isKeyWindow: true))
        XCTAssertFalse(terminal.hasMarkedText())
        XCTAssertEqual(sink.bytes, [3])
        let release = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: .control, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{03}", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8)!
        XCTAssertTrue(window.routeKeyRelease(release, isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(event, isKeyWindow: false)); XCTAssertEqual(sink.bytes, [3])
        let editor = NSTextView(frame: .zero); terminal.addSubview(editor); window.makeFirstResponder(editor)
        XCTAssertFalse(window.routeShortcut(event, isKeyWindow: true)); XCTAssertEqual(sink.bytes, [3])
        window.makeFirstResponder(terminal)
        terminal.feed(text: "\u{1b}[>1u")
        try await Task.sleep(for: .milliseconds(50))
        sink.bytes = []; XCTAssertTrue(window.routeShortcut(event, isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[99;5u".utf8))
    }
    func testHomeEndAreNavigationKeysEvenWhenMacMarksThemNumericPad() async throws {
        let terminal = DocklarkTerminalView(frame: .zero), sink = InputSink(), window = window(terminal)
        defer { window.close() }; terminal.terminalDelegate = sink
        let home = key(String(UnicodeScalar(NSHomeFunctionKey)!), code: 115, flags: [.numericPad, .function])
        let end = key(String(UnicodeScalar(NSEndFunctionKey)!), code: 119, flags: [.numericPad, .function])
        XCTAssertTrue(window.routeShortcut(home, isKeyWindow: true)); XCTAssertTrue(window.routeShortcut(end, isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[H\u{1b}[F".utf8))
        terminal.feed(text: "\u{1b}[?1h\u{1b}=") // Vim's cursor and numeric-keypad application modes.
        try await Task.sleep(for: .milliseconds(50))
        sink.bytes = []
        XCTAssertTrue(window.routeShortcut(home, isKeyWindow: true)); XCTAssertTrue(window.routeShortcut(end, isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}OH\u{1b}OF".utf8))
    }
    func testComposerReturnShiftReturnRepeatAndIME() {
        let editor = CommandComposerView(frame: .zero), window = window(editor)
        defer { window.close() }
        var submitted = 0; editor.onSubmit = { submitted += 1 }
        editor.string = "pwd"
        editor.keyDown(with: key("\r", code: 36)); XCTAssertEqual(submitted, 1)
        editor.keyDown(with: key("\r", code: 36, repeatKey: true)); XCTAssertEqual(submitted, 1)
        editor.keyDown(with: key("\r", code: 76)); XCTAssertEqual(submitted, 2)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.keyDown(with: key("\r", code: 36, flags: .shift))
        XCTAssertEqual(submitted, 2); XCTAssertTrue(editor.string.contains("\n"))
        editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.keyDown(with: key("\r", code: 36)); XCTAssertEqual(submitted, 2)
        editor.unmarkText(); editor.keyDown(with: key("\r", code: 36)); XCTAssertEqual(submitted, 3)
    }

    func testFourArrowRepeatsPreserveNormalAndApplicationCursorEncoding() async throws {
        let terminal = DocklarkTerminalView(frame: .zero), sink = InputSink(), window = window(terminal)
        defer { window.close() }; terminal.terminalDelegate = sink
        for application in [false, true] {
            terminal.feed(text: application ? "\u{1b}[?1h" : "\u{1b}[?1l")
            try await Task.sleep(for: .milliseconds(60))
            for (scalar, code, suffix) in [(NSLeftArrowFunctionKey, UInt16(123), "D"), (NSRightArrowFunctionKey, 124, "C"),
                                          (NSDownArrowFunctionKey, 125, "B"), (NSUpArrowFunctionKey, 126, "A")] {
                let text = String(UnicodeScalar(scalar)!), sequence = "\u{1b}" + (application ? "O" : "[") + suffix
                sink.bytes = []
                XCTAssertTrue(window.routeShortcut(key(text, code: code, flags: [.numericPad, .function]), isKeyWindow: true))
                XCTAssertEqual(sink.bytes, Array(sequence.utf8))
                for (time, count) in [(0.8, 1), (1, 1), (2, 2), (3, 3), (5, 5), (12, 12)] {
                    sink.bytes = []
                    XCTAssertTrue(window.routeShortcut(key(text, code: code, repeatKey: true, timestamp: time), isKeyWindow: true))
                    XCTAssertEqual(sink.bytes, Array(String(repeating: sequence, count: count).utf8))
                }
                XCTAssertTrue(window.routeKeyRelease(key(text, code: code, type: .keyUp), isKeyWindow: true))
                sink.bytes = []
                XCTAssertTrue(window.routeShortcut(key(text, code: code, repeatKey: true, timestamp: 13), isKeyWindow: true))
                XCTAssertTrue(sink.bytes.isEmpty, "Orphan repeats must not restart a released press")
            }
        }
    }

    func testKittyArrowAccelerationReportsOnePressRepeatsAndOneRelease() async throws {
        let terminal = DocklarkTerminalView(frame: .zero), sink = InputSink(), window = window(terminal)
        defer { window.close() }; terminal.terminalDelegate = sink
        terminal.feed(text: "\u{1b}[>3u"); try await Task.sleep(for: .milliseconds(60))
        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        XCTAssertTrue(window.routeShortcut(key(left, code: 123), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[D".utf8))
        sink.bytes = []
        XCTAssertTrue(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 3), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array(String(repeating: "\u{1b}[1;1:2D", count: 3).utf8))
        sink.bytes = []
        XCTAssertTrue(DocklarkApplication.routeTerminalInterruptRelease(key(left, code: 123, type: .keyUp), window: window, isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[1;1:3D".utf8))
        XCTAssertFalse(window.hasArrowPress(123))
    }

    func testArrowsResetForOtherKeysModifiersAndIMEWithoutStealingEditing() {
        let terminal = DocklarkTerminalView(frame: .zero), sink = InputSink(), window = window(terminal)
        defer { window.close() }; terminal.terminalDelegate = sink
        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        XCTAssertTrue(window.routeShortcut(key(left, code: 123), isKeyWindow: true))
        XCTAssertTrue(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 3), isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(key("a", code: 0), isKeyWindow: true))
        sink.bytes = []
        XCTAssertTrue(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 4), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[D".utf8))
        for modifier in [NSEvent.ModifierFlags.control, .option, .command, .shift] {
            XCTAssertFalse(window.routeShortcut(key(left, code: 123, flags: modifier, repeatKey: true, timestamp: 10), isKeyWindow: true))
        }
        // Changing flags without another keyDown also resets the hold duration.
        window.sendEvent(key("", code: 56, flags: .shift, type: .flagsChanged))
        sink.bytes = []
        XCTAssertTrue(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 12), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[D".utf8))
        terminal.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        sink.bytes = []
        XCTAssertFalse(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 15), isKeyWindow: true))
        XCTAssertTrue(sink.bytes.isEmpty); terminal.unmarkText()
        XCTAssertTrue(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 16), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[D".utf8))
        XCTAssertTrue(window.routeKeyRelease(key(left, code: 123, type: .keyUp), isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(key(left, code: 123, flags: .shift, timestamp: 20), isKeyWindow: true))
        sink.bytes = []
        XCTAssertTrue(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 25), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[D".utf8), "Releasing a modifier resumes ordinary movement from base speed")
    }

    func testArrowPressCannotCrossFocusWindowOrSessionGeneration() {
        let terminal = DocklarkTerminalView(frame: .zero), sink = InputSink(), window = window(terminal)
        defer { window.close() }; terminal.terminalDelegate = sink
        let other = DocklarkTerminalView(frame: .zero), otherSink = InputSink()
        terminal.addSubview(other); other.terminalDelegate = otherSink
        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        var generation = UUID(); terminal.inputTargetToken = { generation }
        for boundary in 0..<3 {
            window.makeFirstResponder(terminal)
            XCTAssertTrue(window.routeShortcut(key(left, code: 123), isKeyWindow: true))
            sink.bytes = []; otherSink.bytes = []
            if boundary == 0 { window.makeFirstResponder(other) }
            if boundary == 1 { generation = UUID() }
            if boundary == 2 { window.resignKey() }
            XCTAssertTrue(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 5), isKeyWindow: true))
            XCTAssertTrue(sink.bytes.isEmpty); XCTAssertTrue(otherSink.bytes.isEmpty)
            XCTAssertTrue(window.routeKeyRelease(key(left, code: 123, type: .keyUp), isKeyWindow: true))
            XCTAssertTrue(sink.bytes.isEmpty); XCTAssertTrue(otherSink.bytes.isEmpty)
        }
        window.makeFirstResponder(terminal)
        XCTAssertTrue(window.routeShortcut(key(left, code: 123, timestamp: 20), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[D".utf8))
        window.cancelArrowKeys(for: other); sink.bytes = []
        XCTAssertTrue(window.routeShortcut(key(left, code: 123, repeatKey: true, timestamp: 25), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array(String(repeating: "\u{1b}[D", count: 5).utf8), "A background session cannot reset the active hold")
    }
    func testArrowRepeatsRespectTransportCapacityWithoutCatchingUp() {
        let terminal = DocklarkTerminalView(frame: .zero), sink = InputSink(), window = window(terminal)
        defer { window.close() }; terminal.terminalDelegate = sink
        var capacity = 0
        terminal.repeatCapacity = { capacity }
        let text = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        XCTAssertTrue(window.routeShortcut(key(text, code: 124, timestamp: 0), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[C".utf8))
        capacity = 3
        XCTAssertTrue(window.routeShortcut(key(text, code: 124, repeatKey: true, timestamp: 100), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array(String(repeating: "\u{1b}[C", count: 4).utf8))
        capacity = 0
        XCTAssertTrue(window.routeShortcut(key(text, code: 124, repeatKey: true, timestamp: 200), isKeyWindow: true))
        XCTAssertEqual(sink.bytes.count, 12)
    }
    func testMenuTrackingLeavesNavigationWithAppKit() {
        let terminal = DocklarkTerminalView(frame: .zero), sink = InputSink(), window = window(terminal)
        defer { window.close() }; terminal.terminalDelegate = sink
        let checked = InputTestFlag()
        let event = key(String(UnicodeScalar(NSRightArrowFunctionKey)!), code: 124)
        let check: @MainActor @Sendable () -> Void = {
            XCTAssertFalse(window.routeShortcut(event, isKeyWindow: true))
            XCTAssertTrue(sink.bytes.isEmpty); checked.value = true
        }
        RunLoop.main.perform(inModes: [.eventTracking]) { MainActor.assumeIsolated { check() } }
        RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.05))
        XCTAssertTrue(checked.value)
    }

}
