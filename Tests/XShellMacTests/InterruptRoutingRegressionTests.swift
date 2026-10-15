import AppKit
import Darwin
import XCTest
import SwiftTerm
import SessionCore
@testable import XShellMac

@MainActor
private final class InterruptSink: NSObject, TerminalViewDelegate {
    var bytes: [UInt8] = []
    var onSend: ((ArraySlice<UInt8>) -> Void)?
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes += data; onSend?(data) }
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
private final class InterruptPTY: LocalProcessDelegate {
    var output = ""
    var exited = false
    nonisolated func getWindowSize() -> winsize { winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0) }
    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { output += String(decoding: slice, as: UTF8.self) }
    }
    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated { exited = true }
    }
    nonisolated func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        MainActor.assumeIsolated { exited = true; XCTFail("PTY launch failed: \(error)") }
    }
}

@MainActor
final class InterruptRoutingRegressionTests: XCTestCase {
    private func event(_ type: NSEvent.EventType = .keyDown, flags: NSEvent.ModifierFlags = .control,
                       repeating: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: flags.contains(.command) ? "c" : "\u{03}", charactersIgnoringModifiers: "c", isARepeat: repeating, keyCode: 8)!
    }
    private func workspace(_ directory: URL) -> SessionWindowController {
        _ = NSApplication.shared
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        workspace.open(ConnectionProfile(name: "offline", host: "example.invalid", username: "offline"), startImmediately: false)
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        return workspace
    }
    func testEmptyComposerInterruptsOnlyActiveSessionDespiteBroadcastScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let first = try XCTUnwrap(workspace.selected), firstSink = InterruptSink(), secondSink = InterruptSink()
        first.terminal.terminalDelegate = firstSink
        workspace.open(ConnectionProfile(name: "second", host: "example.invalid", username: "offline"), startImmediately: false)
        let second = try XCTUnwrap(workspace.selected); second.terminal.terminalDelegate = secondSink
        workspace.commandController.setScope(.allWindows)
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow)
        window.makeFirstResponder(workspace.commandController.composer)
        XCTAssertTrue(window.routeShortcut(event(), isKeyWindow: true))
        XCTAssertEqual(secondSink.bytes, [3]); XCTAssertTrue(firstSink.bytes.isEmpty)
        XCTAssertTrue(window.firstResponder === workspace.commandController.composer)
    }
    func testDraftIMEEditorsAndOtherShortcutsAreNotForwarded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow)
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink()
        terminal.terminalDelegate = sink
        let composer = workspace.commandController.composer; window.makeFirstResponder(composer)
        for text in ["draft", " "] {
            composer.string = text
            XCTAssertFalse(window.routeShortcut(event(), isKeyWindow: true))
        }
        composer.string = ""
        composer.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(window.routeShortcut(event(), isKeyWindow: true))
        composer.unmarkText(); composer.string = ""
        XCTAssertFalse(window.routeShortcut(event(flags: [.control, .shift]), isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(event(flags: .command), isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(event(), isKeyWindow: false))
        let editor = NSTextView(frame: .zero); terminal.addSubview(editor); window.makeFirstResponder(editor)
        XCTAssertFalse(window.routeShortcut(event(), isKeyWindow: true))
        XCTAssertTrue(sink.bytes.isEmpty)
    }
    func testTerminalSelectionAndCompositionProduceOneInterruptWithoutClipboardChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink()
        terminal.terminalDelegate = sink; terminal.feed(text: "selection")
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow); window.makeFirstResponder(terminal)
        terminal.selectAll()
        terminal.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let clipboard = NSPasteboard.general.changeCount
        XCTAssertTrue(window.routeShortcut(event(), isKeyWindow: true))
        XCTAssertTrue(window.routeShortcut(event(repeating: true), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, [3]); XCTAssertFalse(terminal.hasMarkedText())
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard)
    }
    func testComposerKittyPressAndReleaseArePaired() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink()
        terminal.terminalDelegate = sink; terminal.feed(text: "\u{1b}[>3u")
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow)
        window.makeFirstResponder(workspace.commandController.composer)
        XCTAssertTrue(window.routeShortcut(event(), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[99;5u".utf8))
        XCTAssertTrue(window.routeKeyRelease(event(.keyUp), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[99;5u\u{1b}[99;5:3u".utf8))
    }
    func testReconnectRejectsLateKittyRelease() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink()
        terminal.terminalDelegate = sink; terminal.feed(text: "\u{1b}[>3u")
        var generation = UUID(); terminal.inputTargetToken = { generation }
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow)
        window.makeFirstResponder(workspace.commandController.composer)
        XCTAssertTrue(window.routeShortcut(event(), isKeyWindow: true))
        let press = sink.bytes; generation = UUID()
        XCTAssertTrue(window.routeKeyRelease(event(.keyUp), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, press)
    }
    func testUnavailableProductionSessionNeverCallsEncoder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let session = try XCTUnwrap(workspace.selected)
        var emitted = false
        XCTAssertFalse(session.forwardInterrupt(origin: .composer) { emitted = true })
        XCTAssertFalse(session.forwardInterrupt(origin: .terminal) { emitted = true })
        XCTAssertFalse(emitted); XCTAssertFalse(session.isRunning)
    }
    func testCommandCCopiesSelectionAndExplicitCopyNeverInterrupts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        let clipboard = NSPasteboard.general
        let saved = (clipboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        defer {
            clipboard.clearContents()
            clipboard.writeObjects(saved.map { values in
                let item = NSPasteboardItem(); for (type, data) in values { item.setData(data, forType: type) }; return item
            })
            workspace.window?.close(); try? FileManager.default.removeItem(at: directory)
        }
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink()
        terminal.terminalDelegate = sink; terminal.feed(text: "copy-this-selection")
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow); window.makeFirstResponder(terminal)
        terminal.selectAll()
        XCTAssertTrue(window.routeShortcut(event(flags: .command), isKeyWindow: true))
        XCTAssertTrue(clipboard.string(forType: .string)?.contains("copy-this-selection") == true)
        XCTAssertTrue(sink.bytes.isEmpty)
        terminal.selectNone(); let count = clipboard.changeCount
        terminal.copy(terminal) // Edit menu/right-click Copy stays Copy, even without selection.
        XCTAssertTrue(sink.bytes.isEmpty); XCTAssertEqual(clipboard.changeCount, count)
    }
    func testCommandCWithoutSelectionDiscardsPreeditAndDispatchesOncePerPress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink()
        terminal.terminalDelegate = sink
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow); window.makeFirstResponder(terminal)
        terminal.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let press = event(flags: .command), clipboard = NSPasteboard.general.changeCount
        XCTAssertTrue(window.routeShortcut(press, isKeyWindow: true))
        XCTAssertTrue(window.routeShortcut(press, isKeyWindow: true)) // Same event offered by another AppKit route.
        XCTAssertTrue(window.routeShortcut(event(flags: .command, repeating: true), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, [3]); XCTAssertFalse(terminal.hasMarkedText())
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard)
        XCTAssertTrue(window.routeKeyRelease(event(.keyUp, flags: .command), isKeyWindow: true))
        XCTAssertTrue(window.routeShortcut(event(flags: .command), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, [3, 3])
    }
    func testCommandCUsesControlModifiersForKittyPressAndReleaseAndRejectsStaleRelease() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink()
        terminal.terminalDelegate = sink; terminal.feed(text: "\u{1b}[>3u")
        var generation = UUID(); terminal.inputTargetToken = { generation }
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow); window.makeFirstResponder(terminal)
        XCTAssertTrue(window.routeShortcut(event(flags: .command), isKeyWindow: true))
        XCTAssertTrue(window.routeKeyRelease(event(.keyUp, flags: .command), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, Array("\u{1b}[99;5u\u{1b}[99;5:3u".utf8))
        XCTAssertTrue(window.routeShortcut(event(flags: .command), isKeyWindow: true))
        let before = sink.bytes; generation = UUID()
        XCTAssertTrue(window.routeKeyRelease(event(.keyUp, flags: .command), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, before)
        let editor = NSTextView(frame: .zero); terminal.addSubview(editor); window.makeFirstResponder(editor)
        XCTAssertFalse(window.routeShortcut(event(flags: .command), isKeyWindow: true))
        XCTAssertEqual(sink.bytes, before)
    }
    func testCommandCReleaseDoesNotReachNewlySelectedTerminal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink(), otherSink = InterruptSink()
        terminal.terminalDelegate = sink; terminal.feed(text: "\u{1b}[>3u")
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow); window.makeFirstResponder(terminal)
        XCTAssertTrue(window.routeShortcut(event(flags: .command), isKeyWindow: true))
        workspace.open(ConnectionProfile(name: "second", host: "example.invalid", username: "offline"), startImmediately: false)
        let other = try XCTUnwrap(workspace.selected?.terminal); other.terminalDelegate = otherSink
        window.makeFirstResponder(other)
        XCTAssertTrue(window.routeKeyRelease(event(.keyUp, flags: .command), isKeyWindow: true))
        XCTAssertTrue(otherSink.bytes.isEmpty)
    }
    func testApplicationDeliversOwnedCommandCReleasesBeforeAppKitAndAllowsNextPress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let terminal = try XCTUnwrap(workspace.selected?.terminal), sink = InterruptSink()
        terminal.terminalDelegate = sink; terminal.feed(text: "\u{1b}[>3u")
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow); window.makeFirstResponder(terminal)
        let release = event(.keyUp, flags: .command)
        XCTAssertFalse(DocklarkApplication.routeTerminalInterruptRelease(release, window: window, isKeyWindow: true))
        for _ in 0..<2 {
            XCTAssertTrue(window.routeShortcut(event(flags: .command), isKeyWindow: true))
            XCTAssertFalse(DocklarkApplication.routeTerminalInterruptRelease(release, window: window, isKeyWindow: false))
            XCTAssertTrue(DocklarkApplication.routeTerminalInterruptRelease(release, window: window, isKeyWindow: true))
            XCTAssertFalse(window.hasInterruptPress(8))
            XCTAssertFalse(window.routeKeyRelease(release, isKeyWindow: true))
        }
        XCTAssertEqual(sink.bytes, Array(String(repeating: "\u{1b}[99;5u\u{1b}[99;5:3u", count: 2).utf8))
    }
    func testControlCStopsRealLocalPTYForegroundJobAndShellRemainsUsable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = workspace(directory), receiver = InterruptPTY(), sink = InterruptSink()
        let process = LocalProcess(delegate: receiver, dispatchQueue: .main)
        defer { process.terminate(); workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        let terminal = try XCTUnwrap(workspace.selected?.terminal); terminal.terminalDelegate = sink
        sink.onSend = { data in process.send(data: data) { _ in } }
        process.startProcess(executable: "/bin/sh", args: ["-c",
            "trap 'printf INTERRUPTED' INT; /bin/sh -c 'printf READY; exec sleep 60'; printf SHELL_READY; read answer; printf 'ALIVE:%s\\n' \"$answer\""],
            environment: ["PATH=/usr/bin:/bin", "TERM=xterm-256color"])
        var deadline = ContinuousClock.now + .seconds(5)
        while !receiver.output.contains("READY") && !receiver.exited && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(receiver.output.contains("READY"))
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow); window.makeFirstResponder(terminal)
        XCTAssertTrue(window.routeShortcut(event(), isKeyWindow: true))
        deadline = ContinuousClock.now + .seconds(5)
        while !receiver.output.contains("SHELL_READY") && !receiver.exited && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(receiver.output.contains("INTERRUPTED")); XCTAssertTrue(receiver.output.contains("SHELL_READY"))
        XCTAssertFalse(receiver.exited)
        process.send(data: Array("ok\n".utf8)[...]) { _ in }
        deadline = ContinuousClock.now + .seconds(5)
        while !receiver.output.contains("ALIVE:ok") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(receiver.output.contains("ALIVE:ok"))
    }
}
