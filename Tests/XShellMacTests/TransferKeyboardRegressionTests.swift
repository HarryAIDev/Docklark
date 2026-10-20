import AppKit
import XCTest
import SwiftTerm
import SessionCore
@testable import XShellMac

@MainActor
private final class RegressionInputSink: NSObject, TerminalViewDelegate {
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
final class TransferKeyboardRegressionTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let suite = "Docklark.Regression.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }
    private func key(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }
    private func function(_ scalar: Int, code: UInt16, flags: NSEvent.ModifierFlags = [.numericPad, .function], type: NSEvent.EventType = .keyDown) -> NSEvent {
        key(String(UnicodeScalar(scalar)!), code: code, flags: flags, type: type)
    }
    private func setupTerminal() -> (DocklarkTerminalView, RegressionInputSink, DocklarkWindow) {
        _ = NSApplication.shared
        let terminal = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400)), sink = RegressionInputSink()
        terminal.keyboardDefaults = defaults(); terminal.terminalDelegate = sink
        let window = DocklarkWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = terminal; window.makeFirstResponder(terminal)
        return (terminal, sink, window)
    }
    func testDedicatedNavigationAndPCInsertHelpInVimModes() async throws {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        terminal.feed(text: "\u{1b}[?1h\u{1b}=")
        try await Task.sleep(for: .milliseconds(80))
        let cases: [(Int, UInt16, String)] = [
            (NSHomeFunctionKey, 115, "\u{1b}OH"), (NSEndFunctionKey, 119, "\u{1b}OF"),
            (NSInsertFunctionKey, 114, "\u{1b}[2~"), (NSHelpFunctionKey, 114, "\u{1b}[2~"),
            (NSDeleteFunctionKey, 117, "\u{1b}[3~"), (NSPageUpFunctionKey, 116, "\u{1b}[5~"),
            (NSPageDownFunctionKey, 121, "\u{1b}[6~")
        ]
        for (scalar, code, expected) in cases {
            sink.bytes = []
            XCTAssertTrue(window.routeShortcut(function(scalar, code: code), isKeyWindow: true))
            XCTAssertEqual(sink.bytes, Array(expected.utf8), "code=\(code)")
        }
    }
    func testApplicationRoutesInsertAndHelpBeforeDefaultDispatchExactlyOnce() {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        for scalar in [NSInsertFunctionKey, NSHelpFunctionKey] {
            sink.bytes = []
            let press = function(scalar, code: 114, flags: [.help, .numericPad, .function])
            XCTAssertTrue(DocklarkApplication.routeTerminalInsert(press, window: window, isKeyWindow: true))
            XCTAssertTrue(DocklarkApplication.routeTerminalInsert(press, window: window, isKeyWindow: true))
            XCTAssertEqual(sink.bytes, Array("\u{1b}[2~".utf8))
            XCTAssertTrue(DocklarkApplication.routeTerminalInsert(function(scalar, code: 114, type: .keyUp), window: window, isKeyWindow: true))
        }
        sink.bytes = []
        let flags = key("", code: 114, flags: .help, type: .flagsChanged)
        XCTAssertTrue(DocklarkApplication.routeTerminalInsert(flags, window: window, isKeyWindow: true))
        XCTAssertTrue(DocklarkApplication.routeTerminalInsert(key("", code: 114, type: .flagsChanged), window: window, isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[2~".utf8))
        XCTAssertTrue(terminal.navigationKeyPresses.isEmpty)
    }
    func testApplicationInsertRespectsFocusIMECommandAndModifiedInsert() {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        let press = function(NSHelpFunctionKey, code: 114, flags: [.help, .function])
        XCTAssertFalse(DocklarkApplication.routeTerminalInsert(press, window: window, isKeyWindow: false))
        XCTAssertFalse(DocklarkApplication.routeTerminalInsert(function(NSHelpFunctionKey, code: 114, flags: [.command, .help]), window: window, isKeyWindow: true))
        terminal.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(DocklarkApplication.routeTerminalInsert(press, window: window, isKeyWindow: true))
        terminal.unmarkText()
        let editor = NSTextView(frame: .zero); terminal.addSubview(editor); window.makeFirstResponder(editor)
        XCTAssertFalse(DocklarkApplication.routeTerminalInsert(press, window: window, isKeyWindow: true))
        XCTAssertTrue(sink.bytes.isEmpty); window.makeFirstResponder(terminal)
        XCTAssertTrue(DocklarkApplication.routeTerminalInsert(function(NSInsertFunctionKey, code: 114, flags: [.control, .help]), window: window, isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[2;5~".utf8))
    }
    func testInsertReleaseStaysWithOriginalTerminalAndDiscardsStaleGeneration() async throws {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        let other = DocklarkTerminalView(frame: .zero), otherSink = RegressionInputSink()
        terminal.addSubview(other); other.terminalDelegate = otherSink
        terminal.feed(text: "\u{1b}[>3u"); try await Task.sleep(for: .milliseconds(80))
        var generation = UUID(); terminal.inputTargetToken = { generation }
        let press = function(NSHelpFunctionKey, code: 114, flags: [.help, .function])
        let release = function(NSHelpFunctionKey, code: 114, type: .keyUp)
        XCTAssertTrue(DocklarkApplication.routeTerminalInsert(press, window: window, isKeyWindow: true))
        let pressedCount = sink.bytes.count; window.makeFirstResponder(other)
        XCTAssertTrue(DocklarkApplication.routeTerminalInsert(release, window: window, isKeyWindow: true))
        // SwiftTerm clears its reported-key set on blur. The host must consume
        // this release without delivering it to the newly focused terminal.
        XCTAssertEqual(sink.bytes.count, pressedCount); XCTAssertTrue(otherSink.bytes.isEmpty)
        XCTAssertTrue(terminal.navigationKeyPresses.isEmpty)
        window.makeFirstResponder(terminal); sink.bytes = []
        XCTAssertTrue(DocklarkApplication.routeTerminalInsert(press, window: window, isKeyWindow: true))
        let before = sink.bytes; generation = UUID()
        XCTAssertTrue(DocklarkApplication.routeTerminalInsert(release, window: window, isKeyWindow: true))
        XCTAssertEqual(sink.bytes, before); XCTAssertTrue(terminal.navigationKeyPresses.isEmpty)
    }
    func testModifiedNavigationKeepsModifiersInsteadOfBecomingKeypad() async throws {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        terminal.feed(text: "\u{1b}[?1h\u{1b}="); try await Task.sleep(for: .milliseconds(80))
        for (flags, expected) in [(NSEvent.ModifierFlags.control, "\u{1b}[1;5H"), (.shift, "\u{1b}[1;2H"), ([.control, .shift], "\u{1b}[1;6H")] {
            sink.bytes = []
            XCTAssertTrue(window.routeShortcut(function(NSHomeFunctionKey, code: 115, flags: flags.union([.numericPad, .function])), isKeyWindow: true))
            XCTAssertEqual(sink.bytes, Array(expected.utf8))
        }
    }
    func testNumericKeypadIgnoresLegacyApplicationPreferenceAndRemoteMode() async throws {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        terminal.keyboardDefaults.set("application", forKey: "Docklark.Keyboard.KeypadMode")
        let cases: [(String, UInt16)] = [("0",82),("1",83),("2",84),("3",85),("4",86),("5",87),
            ("6",88),("7",89),("8",91),("9",92),(".",65),(",",65),("+",69),("-",78),("*",67),("/",75),("=",81),("\u{03}",76),("\r",76)]
        for mode in ["\u{1b}[?1h\u{1b}=", "\u{1b}[?1l\u{1b}>", "\u{1b}[?66h"] {
            terminal.feed(text: mode); try await Task.sleep(for: .milliseconds(80))
            sink.bytes = []
            for (text, code) in cases {
                XCTAssertTrue(window.routeShortcut(key(text, code: code, flags: .numericPad), isKeyWindow: true))
                _ = window.routeKeyRelease(key(text, code: code, flags: .numericPad, type: .keyUp), isKeyWindow: true)
            }
            XCTAssertEqual(String(decoding: sink.bytes, as: UTF8.self), "0123456789.,+-*/=\r\r")
        }
        sink.bytes = []
        let repeated = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .numericPad,
            timestamp: 1, windowNumber: window.windowNumber, context: nil, characters: "1",
            charactersIgnoringModifiers: "1", isARepeat: true, keyCode: 83)!
        XCTAssertTrue(window.routeShortcut(repeated, isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("1".utf8))
        XCTAssertFalse(terminal.makeKeyboardMenu().submenu!.items.contains { ($0.representedObject as? String) == "application" })
        let second = DocklarkTerminalView(frame: .zero); second.keyboardDefaults = terminal.keyboardDefaults
        second.terminalDelegate = sink; second.feed(text: "\u{1b}=")
        try await Task.sleep(for: .milliseconds(80))
        sink.bytes = []
        XCTAssertTrue(second.routePhysicalTerminalKey(key("1", code: 83, flags: .numericPad)))
        XCTAssertEqual(sink.bytes, Array("1".utf8))
    }
    func testNumericKeypadStillHonorsExplicitKeyMappings() {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        terminal.canPaste = { true }
        terminal.keyboardDefaults.set(#"[{"keyCode":83,"modifiers":[],"text":"mapped"}]"#, forKey: "Docklark.Keyboard.Mappings")
        XCTAssertTrue(window.routeShortcut(key("1", code: 83, flags: .numericPad), isKeyWindow: true))
        XCTAssertTrue(window.routeKeyRelease(key("1", code: 83, type: .keyUp), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("mapped".utf8))
    }
    func testKeypadPolicyDoesNotStealIMEHostShortcutsOrOtherControls() {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        let number = key("1", code: 83, flags: .numericPad)
        XCTAssertFalse(window.routeShortcut(number, isKeyWindow: false))
        for flags in [NSEvent.ModifierFlags.command, .control, .option] {
            XCTAssertFalse(window.routeShortcut(key("1", code: 83, flags: flags.union(.numericPad)), isKeyWindow: true))
        }
        XCTAssertFalse(window.routeShortcut(key("1", code: 18, flags: .numericPad), isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(function(NSHomeFunctionKey, code: 89), isKeyWindow: true)) // actual keypad, NumLock off
        terminal.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(window.routeShortcut(number, isKeyWindow: true)); XCTAssertTrue(terminal.hasMarkedText())
        terminal.unmarkText()
        let editor = NSTextView(frame: .zero); terminal.addSubview(editor); window.makeFirstResponder(editor)
        XCTAssertFalse(window.routeShortcut(number, isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(function(NSInsertFunctionKey, code: 114), isKeyWindow: true))
        XCTAssertTrue(sink.bytes.isEmpty)
    }
    func testEnhancedProtocolKeepsKeypadIdentityAndMatchesNormalizedReleases() async throws {
        let (terminal, sink, window) = setupTerminal(); defer { window.close() }
        let (reference, referenceSink, referenceWindow) = setupTerminal(); defer { referenceWindow.close() }
        terminal.keyboardDefaults.set("application", forKey: "Docklark.Keyboard.KeypadMode")
        for view in [terminal, reference] { view.feed(text: "\u{1b}=\u{1b}[>3u") }
        try await Task.sleep(for: .milliseconds(80))
        let number = key("1", code: 83, flags: .numericPad)
        XCTAssertFalse(window.routeShortcut(number, isKeyWindow: true)); terminal.keyDown(with: number)
        reference.keyDown(with: number); XCTAssertEqual(sink.bytes, referenceSink.bytes)
        let release = key("1", code: 83, flags: .numericPad, type: .keyUp)
        if !window.routeKeyRelease(release, isKeyWindow: true) { terminal.keyUp(with: release) }
        reference.keyUp(with: release); XCTAssertEqual(sink.bytes, referenceSink.bytes)
        sink.bytes = []; referenceSink.bytes = []
        let press = function(NSHomeFunctionKey, code: 123)
        XCTAssertTrue(window.routeShortcut(press, isKeyWindow: true))
        reference.keyDown(with: function(NSHomeFunctionKey, code: 123, flags: .function))
        // Fn was released before the arrow: the physical release may now say Left.
        XCTAssertTrue(window.routeKeyRelease(function(NSLeftArrowFunctionKey, code: 123, type: .keyUp), isKeyWindow: true))
        reference.keyUp(with: function(NSHomeFunctionKey, code: 123, flags: .function, type: .keyUp))
        XCTAssertEqual(sink.bytes, referenceSink.bytes)
        XCTAssertTrue(terminal.navigationKeyPresses.isEmpty)
    }
    func testProgressAnimationTransitionReuseRecoveryAndConfirmation() async throws {
        _ = NSApplication.shared
        let defaults = defaults(); defaults.set(false, forKey: "Docklark.Transfer.AutoClose")
        let controller = TransferWindowController(sessionName: { "回归测试 · 离线传输" }, defaults: defaults)
        defer { controller.window?.close() }
        var state = TransferPresentation()
        state.consume(.started(upload: true), at: 0); controller.update(state)
        XCTAssertTrue(controller.progress.isIndeterminate)
        state.consume(.fileStarted(name: "test.tar.gz", size: 24_000_000), at: 1); controller.update(state)
        XCTAssertFalse(controller.progress.isIndeterminate); XCTAssertEqual(controller.progress.doubleValue, 0)
        state.consume(.sending(name: "test.tar.gz", bytes: 13_000_000, total: 24_000_000), at: 2)
        state.consume(.progress(name: "test.tar.gz", bytes: 12_000_000, total: 24_000_000), at: 2)
        for _ in 0..<10 { controller.update(state) }
        XCTAssertFalse(controller.progress.isIndeterminate); XCTAssertEqual(controller.progress.doubleValue, 0.5)
        XCTAssertEqual(controller.percentage.stringValue, "50.0%")
        try await Task.sleep(for: .milliseconds(80))
        try capture(controller.window, name: "transfer-confirmed-progress.png")
        state.consume(.retry(reason: "CRC 校验不一致", offset: 12_000_000, attempt: 1), at: 3); controller.update(state)
        XCTAssertFalse(controller.progress.isIndeterminate); XCTAssertEqual(controller.cancelButton.title, L10n.text("transfer_window_controller.cancel_transfer"))
        state.consume(.stage(.confirmingFile), at: 4); controller.update(state)
        XCTAssertTrue(controller.snapshot.isActive); XCTAssertFalse(controller.snapshot.mayAutoClose)
        state.consume(.completed(files: 1, skipped: 0), at: 5); controller.update(state)
        XCTAssertEqual(controller.progress.doubleValue, 1); XCTAssertEqual(controller.cancelButton.title, L10n.text("common.close"))
        state.consume(.started(upload: true), at: 6); controller.update(state)
        XCTAssertTrue(controller.progress.isIndeterminate)
        state.consume(.fileStarted(name: "next", size: 100), at: 7); controller.update(state)
        XCTAssertFalse(controller.progress.isIndeterminate); XCTAssertEqual(controller.progress.doubleValue, 0)
    }
    private func capture(_ window: NSWindow?, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"],
              let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let url = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try data.write(to: url.appendingPathComponent(name))
    }
}
