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
final class TerminalInputTests: XCTestCase {
    private func key(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = [], repeatKey: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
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
}
