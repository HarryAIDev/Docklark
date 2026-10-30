import AppKit
import XCTest
import SwiftTerm
import SessionCore
@testable import Docklark

@MainActor
final class InteractionTests: XCTestCase {
    private func expectTrue(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(value, file: file, line: line) }
    private func expectFalse(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertFalse(value, file: file, line: line) }
    /// Local build-and-run executes these tests too: leave the user's clipboard intact.
    private func preserveClipboard() -> () -> Void {
        let snapshots = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        return {
            let items = snapshots.map { snapshot in
                let item = NSPasteboardItem()
                for (type, data) in snapshot { item.setData(data, forType: type) }
                return item
            }
            NSPasteboard.general.clearContents()
            if !items.isEmpty { NSPasteboard.general.writeObjects(items) }
        }
    }
    private func capture(_ window: NSWindow?, name: String) throws {
        guard let directory = UITestEvidence.directory, let content = window?.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let target = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: target.appendingPathComponent(name))
    }
    private func terminal() -> DocklarkTerminalView {
        _ = NSApplication.shared
        let terminal = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        terminal.feed(text: "Docklark selection 中文\r\n")
        return terminal
    }
    func testSelectionCopiesButSearchDoesNotReplaceClipboard() async throws {
        let restore = preserveClipboard(); defer { restore() }
        let term = terminal(); term.selectAll(); term.copyUserSelection()
        XCTAssertTrue(NSPasteboard.general.string(forType: .string)?.contains("Docklark selection 中文") == true)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString("KEEP", forType: .string)
        term.clearSearch(); XCTAssertTrue(term.findNext("selection"))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "KEEP")
        term.selectNone(); term.copyUserSelection()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "KEEP")
    }
    func testMiddleButtonPastesOnceAndDoesNotAppendReturn() async throws {
        let restore = preserveClipboard(); defer { restore() }
        let term = terminal(); var pasted: [String] = []
        term.canPaste = { true }; term.onPasteText = { pasted.append($0) }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString("pwd", forType: .string)
        let cg = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero, mouseButton: .center))
        cg.flags = [] // Synthetic events must not inherit the user’s currently held modifiers.
        let down = try XCTUnwrap(NSEvent(cgEvent: cg))
        term.otherMouseDown(with: down)
        let upCG = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp, mouseCursorPosition: .zero, mouseButton: .center))
        upCG.flags = []
        term.otherMouseUp(with: try XCTUnwrap(NSEvent(cgEvent: upCG)))
        XCTAssertEqual(pasted, ["pwd"])
        term.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        for _ in 0..<60 where !term.reportsMouseInput(for: down) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(term.reportsMouseInput(for: down), "Wait for the asynchronous terminal mouse-mode update before clicking")
        term.otherMouseDown(with: down); term.otherMouseUp(with: try XCTUnwrap(NSEvent(cgEvent: upCG)))
        XCTAssertEqual(pasted, ["pwd"]) // The application owns the unmodified middle button.
        cg.flags = .maskShift
        term.otherMouseDown(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
        term.otherMouseUp(with: try XCTUnwrap(NSEvent(cgEvent: upCG)))
        XCTAssertEqual(pasted, ["pwd", "pwd"]) // Shift was released before the mouse button.
        term.canPaste = { false }; term.otherMouseDown(with: down)
        XCTAssertEqual(pasted, ["pwd", "pwd"])
    }
    func testMultilinePasteRequiresApprovalAndRechecksSession() {
        let restore = preserveClipboard(); defer { restore() }
        let term = terminal(); var pasted: [String] = []
        term.canPaste = { true }; term.onPasteText = { pasted.append($0) }
        let text = String(repeating: "echo '中文🙂'\n", count: 100) + "whoami"
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        term.approveMultilinePaste = { _ in false }; term.paste(term); XCTAssertTrue(pasted.isEmpty)
        term.approveMultilinePaste = { _ in term.canPaste = { false }; return true }
        term.paste(term); XCTAssertTrue(pasted.isEmpty)
        term.canPaste = { true }; term.approveMultilinePaste = { XCTAssertEqual($0, text); return true }; term.paste(term)
        XCTAssertEqual(pasted, [text])
        var ticket = UUID(); term.inputTargetToken = { ticket }
        term.approveMultilinePaste = { _ in ticket = UUID(); return true }
        term.paste(term); XCTAssertEqual(pasted, [text]) // Same tab, different connection.
    }
    func testContextMenuIsBoundToItsOwnTerminalAndTransferGuards() {
        let first = terminal(), second = terminal(); var calls: [String] = []
        first.onReconnect = { calls.append("first") }; second.onReconnect = { calls.append("second") }
        first.canUpload = { false }; first.canPaste = { false }
        let menu = first.makeContextMenu()
        for title in [L10n.text("common.reconnect"), L10n.text("common.copy"), L10n.text("common.paste"), L10n.text("common.select_all"), L10n.text("common.find"), L10n.text("docklark_terminal_view.upload_files_to_current_directory")] {
            XCTAssertNotNil(menu.items.first { $0.title == title })
        }
        XCTAssertFalse(menu.items.first { $0.title == L10n.text("docklark_terminal_view.upload_files_to_current_directory") }!.isEnabled)
        XCTAssertFalse(menu.items.first { $0.title == L10n.text("common.paste") }!.isEnabled)
        let reconnect = menu.items.first { $0.title == L10n.text("common.reconnect") }!
        XCTAssertTrue(reconnect.target as AnyObject === first)
        NSApp.sendAction(reconnect.action!, to: reconnect.target, from: reconnect)
        XCTAssertEqual(calls, ["first"])
    }
    func testWindowShortcutsOnlyAffectFocusedTerminal() throws {
        _ = NSApplication.shared
        let window = DocklarkWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let term = terminal(); window.contentView = term
        var findCalls = 0; term.onFind = { _ in findCalls += 1 }
        window.orderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(term))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .shift],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "F", charactersIgnoringModifiers: "F", isARepeat: false, keyCode: 3))
        // The CI test host cannot reliably become the frontmost application. Test the
        // real router with both OS-state inputs; production always passes self.isKeyWindow.
        XCTAssertFalse(window.routeShortcut(event, isKeyWindow: false)); XCTAssertEqual(findCalls, 0)
        XCTAssertTrue(window.routeShortcut(event, isKeyWindow: true)); XCTAssertEqual(findCalls, 1)
        let ctrlC = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
        XCTAssertTrue(window.routeShortcut(ctrlC, isKeyWindow: true)) // Explicitly route terminal Ctrl+C once.
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        term.addSubview(input); XCTAssertTrue(window.makeFirstResponder(input))
        XCTAssertFalse(window.routeShortcut(event, isKeyWindow: true))
        XCTAssertEqual(findCalls, 1)
    }
    func testAppearanceSwitchesExistingTerminalAndPreservesSession() async throws {
        _ = NSApplication.shared
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous }
        let suite = "DocklarkTest-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(settings.mode, .system)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let term = terminal(); term.colorSchemeOverride = .system; window.contentView = term; window.orderFront(nil)
        defer { window.close() }
        settings.apply(.light); try await Task.sleep(for: .milliseconds(100))
        let light = try XCTUnwrap(term.nativeBackgroundColor.usingColorSpace(.deviceRGB))
        try capture(window, name: "terminal-light.png")
        settings.apply(.dark); try await Task.sleep(for: .milliseconds(100))
        let dark = try XCTUnwrap(term.nativeBackgroundColor.usingColorSpace(.deviceRGB))
        try capture(window, name: "terminal-dark.png")
        XCTAssertGreaterThan(light.redComponent, dark.redComponent)
        XCTAssertTrue(term.findNext("Docklark"))
        settings.apply(.system); XCTAssertNil(NSApp.appearance)
        XCTAssertEqual(AppearanceSettings(defaults: defaults).mode, .system)
        XCTAssertTrue(AppIdentity.aboutText.contains("Harry")); XCTAssertTrue(AppIdentity.aboutText.contains("docklark.com"))
    }
    func testSearchCurrentAndAllTabsRegexCaseWrapAndNoClipboardSideEffect() async throws {
        let restore = preserveClipboard(); defer { restore() }
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, recents: RecentConnectionsStore(persists: false))
        defer { workspace.window?.close() }
        workspace.open(ConnectionProfile(name: "A", host: "example.invalid", username: "a"), startImmediately: false)
        let first = workspace.selected!
        first.terminal.feed(text: "Hello 2.14.6\r\n")
        workspace.open(ConnectionProfile(name: "B", host: "example.invalid", username: "b"), startImmediately: false)
        let second = workspace.selected!; second.terminal.feed(text: "hello 2.14.7\r\n")
        let finder = TerminalSearchController(workspace: workspace)
        defer { finder.window?.close() }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString("KEEP", forType: .string)
        finder.query.stringValue = "Hello"; finder.caseSensitive.state = .on
        expectFalse(await finder.find(backward: false)) // Selected B is lowercase.
        finder.scope.selectItem(at: 1)
        expectTrue(await finder.find(backward: false)); XCTAssertEqual(workspace.selected?.id, first.id)
        finder.wrap.state = .off; expectFalse(await finder.find(backward: false))
        finder.wrap.state = .on; finder.query.stringValue = "2\\.14\\.[67]"; finder.regex.state = .on
        expectTrue(await finder.find(backward: false))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "KEEP")
        finder.present(prefill: nil)
        try capture(finder.window, name: "terminal-find.png")
        finder.query.stringValue = "["; expectFalse(await finder.find(backward: false))
        XCTAssertEqual(workspace.sessions.count, 2)
    }
}
