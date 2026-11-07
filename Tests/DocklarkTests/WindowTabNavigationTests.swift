import AppKit
import SessionCore
import SwiftTerm
import XCTest
@testable import Docklark

@MainActor
private final class TabNavigationSink: NSObject, TerminalViewDelegate {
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
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor
private final class TabNavigationCheck { var checked = false }

@MainActor
final class WindowTabNavigationTests: XCTestCase {
    private var timestamp: TimeInterval = 1

    private func workspace() throws -> SessionWindowController {
        _ = NSApplication.shared
        let suite = "Docklark.TabNavigation.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let preferences = WorkspaceViewPreferences(defaults: defaults)
        preferences.setVisible(.monitor, false)
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false,
            colors: TerminalColorSettings(defaults: defaults), opacity: WindowOpacitySettings(defaults: defaults), viewPreferences: preferences)
        workspace.commandController.workspaceProvider = { [weak workspace] in [workspace].compactMap { $0 } }
        workspace.showWindow(nil)
        addTeardownBlock { @MainActor in
            let sessions = workspace.sessions
            sessions.forEach { $0.close() }
            for _ in 0..<150 where sessions.contains(where: \.isRunning) { try? await Task.sleep(for: .milliseconds(20)) }
            workspace.window?.close(); defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return workspace
    }
    private func open(_ workspace: SessionWindowController, _ name: String) throws -> SSHSession {
        workspace.open(ConnectionProfile(name: name, host: "example.invalid", username: "offline"), startImmediately: false)
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        return try XCTUnwrap(workspace.selected)
    }
    private func window(_ workspace: SessionWindowController) throws -> DocklarkWindow {
        try XCTUnwrap(workspace.window as? DocklarkWindow)
    }
    private func key(_ window: NSWindow, flags: NSEvent.ModifierFlags = .control, repeating: Bool = false,
                     type: NSEvent.EventType = .keyDown, code: UInt16 = 48, text: String = "\t") -> NSEvent {
        timestamp += 1
        return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: timestamp,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: repeating, keyCode: code)!
    }
    private func press(_ workspace: SessionWindowController, reverse: Bool = false,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let window = try window(workspace)
        XCTAssertTrue(window.routeShortcut(key(window, flags: reverse ? [.control, .shift] : .control), isKeyWindow: true), file: file, line: line)
        XCTAssertTrue(window.routeKeyRelease(key(window, flags: [], type: .keyUp), isKeyWindow: true), file: file, line: line)
    }
    private func split(_ id: UUID, in workspace: SessionWindowController, pane: UUID, edge: PaneEdge) {
        XCTAssertTrue(SessionMoveCoordinator.shared.move(id, from: workspace, to: workspace, pane: pane, edge: edge))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func attach(_ session: SSHSession, to workspace: SessionWindowController) {
        var layout = workspace.layout; layout.insert(session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(session))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }

    func testCyclesNestedSplitsInLayoutOrderAndKeepsTerminalInstances() throws {
        let workspace = try workspace(), window = try window(workspace)
        let a = try open(workspace, "A"), b = try open(workspace, "B")
        let c = try open(workspace, "C"), d = try open(workspace, "D"), pane = workspace.layout.activePane
        split(c.id, in: workspace, pane: pane, edge: .right)
        split(d.id, in: workspace, pane: pane, edge: .bottom)
        XCTAssertEqual(workspace.layout.tabs, [a.id, b.id, d.id, c.id])
        let terminals = workspace.sessions.map { ObjectIdentifier($0.terminal) }
        let generations = workspace.sessions.map(\.inputGeneration)
        workspace.select(a.id)
        for expected in [b, d, c, a] {
            try press(workspace)
            XCTAssertEqual(workspace.selectedTabID, expected.id)
            XCTAssertEqual(workspace.layout.activePane, workspace.layout.containing(expected.id)?.id)
            XCTAssertTrue(window.firstResponder === expected.terminal)
        }
        for expected in [c, d, b, a] { try press(workspace, reverse: true); XCTAssertEqual(workspace.selectedTabID, expected.id) }
        XCTAssertEqual(workspace.sessions.map { ObjectIdentifier($0.terminal) }, terminals)
        XCTAssertEqual(workspace.sessions.map(\.inputGeneration), generations)
        // The old menu / Command-Shift-bracket route still cycles within one group.
        workspace.select(b.id); workspace.selectRelative(1); XCTAssertEqual(workspace.selectedTabID, a.id)
        workspace.select(c.id); workspace.selectRelative(-1); XCTAssertEqual(workspace.selectedTabID, c.id)
    }

    func testOneTabPerPaneAndActualTerminalFocusOverrideStaleActivePane() throws {
        let workspace = try workspace(), window = try window(workspace)
        let a = try open(workspace, "A"), b = try open(workspace, "B"), c = try open(workspace, "C")
        let pane = workspace.layout.activePane
        split(b.id, in: workspace, pane: pane, edge: .right)
        split(c.id, in: workspace, pane: pane, edge: .bottom)
        XCTAssertEqual(workspace.layout.tabs, [a.id, c.id, b.id])
        workspace.select(b.id); XCTAssertTrue(window.makeFirstResponder(a.terminal))
        XCTAssertEqual(workspace.selectedTabID, b.id)
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, c.id)
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, b.id)
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, a.id)
        workspace.arrange(.grid)
        let order = workspace.layout.tabs
        workspace.select(try XCTUnwrap(order.first))
        for id in Array(order.dropFirst()) + [order[0]] { try press(workspace); XCTAssertEqual(workspace.selectedTabID, id) }
    }

    func testNavigationUsesLatestOrderAfterSortingMovingAndClosingTabs() throws {
        let workspace = try workspace(), other = try self.workspace()
        let a = try open(workspace, "A"), b = try open(workspace, "B"), c = try open(workspace, "C")
        var layout = workspace.layout
        XCTAssertTrue(layout.reorder([c.id, a.id, b.id], in: layout.activePane))
        workspace.applyMovedLayout(layout); workspace.select(c.id)
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, a.id)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: other, pane: other.layout.activePane))
        workspace.select(a.id); try press(workspace); XCTAssertEqual(workspace.selectedTabID, c.id)
        XCTAssertEqual(other.selectedTabID, b.id)
        workspace.closeTab(a.id, confirmRunning: false)
        XCTAssertEqual(workspace.layout.tabs, [c.id])
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, c.id)
        workspace.addHomeTab()
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, c.id)
    }

    func testComposerDraftUndoAndOriginalTargetSurviveNavigation() throws {
        let workspace = try workspace(), window = try window(workspace)
        let a = try open(workspace, "A"), b = try open(workspace, "B"), controller = workspace.commandController
        workspace.select(a.id); workspace.focusComposer()
        controller.composer.insertText("echo draft", replacementRange: NSRange(location: NSNotFound, length: 0))
        controller.composer.breakUndoCoalescing()
        controller.composer.setSelectedRange(NSRange(location: 2, length: 3))
        let selection = controller.composer.selectedRange()
        XCTAssertTrue(try XCTUnwrap(controller.composer.undoManager).canUndo)
        try press(workspace)
        XCTAssertEqual(workspace.selectedTabID, b.id); XCTAssertTrue(window.firstResponder === b.terminal)
        XCTAssertEqual(controller.composer.string, "echo draft"); XCTAssertEqual(controller.composer.selectedRange(), selection)
        XCTAssertTrue(try XCTUnwrap(controller.composer.undoManager).canUndo)
        XCTAssertTrue(controller.hasTemporaryScope)
        XCTAssertEqual(controller.currentPlan()?.recipients.map(\.sessionID), [a.id])
        try press(workspace, reverse: true)
        XCTAssertEqual(controller.composer.string, "echo draft")
        // Closing an original recipient must still invalidate the preserved draft.
        workspace.closeTab(a.id, confirmRunning: false)
        XCTAssertTrue(controller.composer.string.isEmpty); XCTAssertFalse(controller.hasTemporaryScope)
        XCTAssertFalse(try XCTUnwrap(controller.composer.undoManager).canUndo)
    }

    func testExistingExplicitDraftTargetsStayUnchangedAndOrdinarySelectionStillClears() throws {
        let workspace = try workspace(), a = try open(workspace, "A"), b = try open(workspace, "B")
        let controller = workspace.commandController
        controller.setSelectedSessions([a.id, b.id]); controller.setScope(.selectedSessions)
        workspace.focusComposer(); controller.useCommand(QuickCommand(name: "draft", text: "echo preserved", mode: .preview, dangerous: true))
        let plan = try XCTUnwrap(controller.currentPlan())
        try press(workspace)
        XCTAssertEqual(controller.composer.string, "echo preserved")
        XCTAssertFalse(controller.hasTemporaryScope)
        XCTAssertTrue(try XCTUnwrap(controller.currentPlan()).hasSameTargets(as: plan))
        controller.setScope(.activeSession)
        controller.composer.replaceDraft(with: "ordinary selection")
        workspace.select(b.id)
        XCTAssertTrue(controller.composer.string.isEmpty)
    }

    func testPreservedDangerousDraftStillConfirmsAndSendsOnlyToOriginalTerminal() async throws {
        let fixture = try TerminalFixture()
        addTeardownBlock { await fixture.cleanup() }
        let workspace = try workspace()
        attach(fixture.session, to: workspace)
        let other = try open(workspace, "Other")
        try await fixture.local()
        workspace.select(fixture.session.id); workspace.focusComposer()
        let controller = workspace.commandController, marker = fixture.directory.appendingPathComponent("navigation-draft")
        controller.useCommand(QuickCommand(name: "dangerous draft",
            text: "printf ORIGINAL > \(SessionBridge.shellQuote(marker.path))", mode: .preview, dangerous: true))
        try press(workspace)
        XCTAssertEqual(workspace.selectedTabID, other.id)
        var confirmations = 0
        controller.approveDelivery = { _, _ in confirmations += 1; return false }
        controller.sendComposer()
        XCTAssertEqual(confirmations, 1); XCTAssertFalse(controller.composer.string.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        controller.approveDelivery = { _, _ in confirmations += 1; return true }
        controller.sendComposer()
        // Creation/truncation precedes printf's write. Wait for the receipt,
        // not merely the file, so a valid delivery cannot be read while empty.
        try await fixture.wait { (try? String(contentsOf: marker, encoding: .utf8)) == "ORIGINAL" }
        XCTAssertEqual(confirmations, 2)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "ORIGINAL")
        XCTAssertTrue(controller.composer.string.isEmpty); XCTAssertFalse(controller.hasTemporaryScope)
        XCTAssertEqual(controller.scope, .activeSession)
        XCTAssertEqual(controller.currentPlan()?.recipients.map(\.sessionID), [other.id])
        XCTAssertFalse(other.isRunning)
    }

    func testStartPagesAndOtherEditorsNavigateAndFocusTheDestination() throws {
        let workspace = try workspace(), window = try window(workspace), a = try open(workspace, "A")
        workspace.addHomeTab()
        let home = try XCTUnwrap(workspace.tab(try XCTUnwrap(workspace.selectedTabID))?.home)
        home.addressField.stringValue = "draft@example.invalid"
        try press(workspace); XCTAssertTrue(window.firstResponder === a.terminal)
        try press(workspace, reverse: true)
        XCTAssertEqual(workspace.selectedTabID, home.id)
        XCTAssertTrue(window.firstResponder === home.addressField || window.firstResponder === home.addressField.currentEditor())
        XCTAssertEqual(home.addressField.stringValue, "draft@example.invalid")
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 30))
        window.contentView?.addSubview(editor); window.makeFirstResponder(editor)
        editor.string = "other input"
        try press(workspace); XCTAssertTrue(window.firstResponder === a.terminal); XCTAssertEqual(editor.string, "other input")
    }

    func testEmptySingleLockedAndHiddenTabs() throws {
        let workspace = try workspace(), window = try window(workspace)
        try press(workspace); XCTAssertTrue(workspace.layout.tabs.isEmpty)
        let a = try open(workspace, "A")
        workspace.focusComposer(); workspace.commandController.composer.string = "one tab"
        try press(workspace)
        XCTAssertTrue(window.firstResponder === workspace.commandController.composer)
        XCTAssertEqual(workspace.commandController.composer.string, "one tab")
        let b = try open(workspace, "B")
        workspace.toggleTabLock(a.id); workspace.viewPreferences.setVisible(.tabs, false)
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, a.id)
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, b.id)
    }

    func testNonKeyOtherWindowModalAndSheetDoNotNavigate() throws {
        let workspace = try workspace(), window = try window(workspace), a = try open(workspace, "A")
        _ = try open(workspace, "B"); workspace.select(a.id)
        let other = try self.workspace(), otherWindow = try self.window(other)
        other.addHomeTab(); other.addHomeTab(); let otherID = other.selectedTabID
        XCTAssertFalse(window.routeShortcut(key(window), isKeyWindow: false))
        XCTAssertFalse(window.routeShortcut(key(otherWindow), isKeyWindow: true))
        try press(workspace); XCTAssertEqual(other.selectedTabID, otherID)
        workspace.select(a.id)
        let dialog = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        dialog.isReleasedWhenClosed = false
        let modal = NSApp.beginModalSession(for: dialog)
        XCTAssertFalse(window.routeShortcut(key(window), isKeyWindow: true))
        XCTAssertEqual(workspace.selectedTabID, a.id)
        NSApp.endModalSession(modal); dialog.orderOut(nil)
        window.beginSheet(dialog)
        XCTAssertTrue(window.attachedSheet === dialog)
        XCTAssertFalse(window.routeShortcut(key(window), isKeyWindow: true))
        XCTAssertEqual(workspace.selectedTabID, a.id)
        window.endSheet(dialog); dialog.close()
    }

    func testCompositionAndMenuTrackingKeepTheirKeys() throws {
        let workspace = try workspace(), window = try window(workspace), a = try open(workspace, "A")
        _ = try open(workspace, "B"); workspace.select(a.id)
        for input in [a.terminal as NSTextInputClient, workspace.commandController.composer as NSTextInputClient] {
            window.makeFirstResponder(input as? NSResponder)
            input.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(window.routeShortcut(key(window), isKeyWindow: true))
            XCTAssertTrue(input.hasMarkedText()); XCTAssertEqual(workspace.selectedTabID, a.id)
            input.unmarkText()
        }
        workspace.focusSelected()
        let checked = TabNavigationCheck(), event = key(window)
        let check: @MainActor @Sendable () -> Void = {
            XCTAssertFalse(window.routeShortcut(event, isKeyWindow: true))
            XCTAssertEqual(workspace.selectedTabID, a.id); checked.checked = true
        }
        RunLoop.main.perform(inModes: [.eventTracking]) { MainActor.assumeIsolated { check() } }
        RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.05))
        XCTAssertTrue(checked.checked)
    }

    func testOneStepPerEventAndRepeatWithOwnedRelease() throws {
        let workspace = try workspace(), window = try window(workspace)
        let a = try open(workspace, "A"), b = try open(workspace, "B"), c = try open(workspace, "C")
        workspace.select(a.id)
        let event = key(window)
        XCTAssertTrue(window.routeShortcut(event, isKeyWindow: true)); XCTAssertEqual(workspace.selectedTabID, b.id)
        XCTAssertTrue(window.routeShortcut(event, isKeyWindow: true)); XCTAssertEqual(workspace.selectedTabID, b.id)
        let repeatEvent = key(window, repeating: true)
        XCTAssertTrue(window.routeShortcut(repeatEvent, isKeyWindow: true)); XCTAssertEqual(workspace.selectedTabID, c.id)
        XCTAssertTrue(window.routeShortcut(repeatEvent, isKeyWindow: true)); XCTAssertEqual(workspace.selectedTabID, c.id)
        XCTAssertTrue(window.routeShortcut(key(window, flags: [.control, .shift], repeating: true), isKeyWindow: true))
        XCTAssertEqual(workspace.selectedTabID, b.id)
        XCTAssertTrue(window.routeShortcut(key(window, flags: [], repeating: true), isKeyWindow: true))
        XCTAssertEqual(workspace.selectedTabID, b.id)
        XCTAssertTrue(DocklarkApplication.routeTerminalInterruptRelease(key(window, flags: .command, type: .keyUp), window: window, isKeyWindow: true))
        XCTAssertFalse(window.hasTabSwitchPress(48))
        XCTAssertFalse(window.routeKeyRelease(key(window, type: .keyUp), isKeyWindow: true))
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, c.id)
    }

    func testResigningWindowInvalidatesRepeatsUntilAnotherPhysicalPress() throws {
        let workspace = try workspace(), window = try window(workspace), a = try open(workspace, "A")
        let b = try open(workspace, "B"); workspace.select(a.id)
        XCTAssertTrue(window.routeShortcut(key(window), isKeyWindow: true))
        window.resignKey()
        XCTAssertTrue(window.routeShortcut(key(window, repeating: true), isKeyWindow: true))
        XCTAssertEqual(workspace.selectedTabID, b.id)
        XCTAssertTrue(window.routeKeyRelease(key(window, flags: [], type: .keyUp), isKeyWindow: true))
        // A repeat entering this window without a press is also consumed without switching.
        XCTAssertTrue(window.routeShortcut(key(window, repeating: true), isKeyWindow: true))
        XCTAssertEqual(workspace.selectedTabID, b.id)
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, a.id)
    }

    func testNavigationNeverSendsTabBytesWithLegacyOrKittyEncodingOrMappings() throws {
        let workspace = try workspace(), window = try window(workspace)
        let a = try open(workspace, "A"), b = try open(workspace, "B")
        let first = TabNavigationSink(), second = TabNavigationSink()
        a.terminal.terminalDelegate = first; b.terminal.terminalDelegate = second
        let suite = "Docklark.TabMappings.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("[{\"keyCode\":48,\"modifiers\":[\"control\"],\"text\":\"must-not-send\"}]", forKey: "Docklark.Keyboard.Mappings")
        for session in [a, b] { session.terminal.keyboardDefaults = defaults; session.terminal.canPaste = { true } }
        for enhanced in [false, true] {
            if enhanced {
                for session in [a, b] {
                    session.terminal.feed(text: "\u{1b}[>31u")
                    XCTAssertFalse(session.terminal.keyboardEnhancementFlags.isEmpty)
                }
            }
            first.bytes = []; second.bytes = []; workspace.select(a.id)
            try press(workspace); try press(workspace, reverse: true)
            XCTAssertTrue(first.bytes.isEmpty); XCTAssertTrue(second.bytes.isEmpty)
            if !enhanced {
                let tab = key(window, flags: [])
                XCTAssertFalse(window.routeShortcut(tab, isKeyWindow: true)); a.terminal.keyDown(with: tab)
                XCTAssertEqual(first.bytes, [9]); first.bytes = []
                let backtab = key(window, flags: .shift, text: "\u{19}")
                XCTAssertFalse(window.routeShortcut(backtab, isKeyWindow: true)); a.terminal.keyDown(with: backtab)
                XCTAssertEqual(first.bytes, Array("\u{1b}[Z".utf8))
            }
        }
        for flags: NSEvent.ModifierFlags in [.command, [.control, .command], [.control, .option], .option] {
            XCTAssertFalse(window.routeShortcut(key(window, flags: flags), isKeyWindow: true))
            XCTAssertEqual(workspace.selectedTabID, a.id)
        }
        XCTAssertFalse(window.routeShortcut(key(window, code: 18), isKeyWindow: true))
    }

    func testWindowEventEntryPointsDoNotRepeatAnAlreadyRoutedEvent() throws {
        let workspace = try workspace(), window = try window(workspace)
        let a = try open(workspace, "A"), b = try open(workspace, "B")
        _ = try open(workspace, "C"); workspace.select(a.id)
        let event = key(window)
        // Positive focus is injected, as in the other routing tests; a test runner
        // cannot reliably become the OS key application while the user is working.
        XCTAssertTrue(window.routeShortcut(event, isKeyWindow: true))
        XCTAssertTrue(window.performKeyEquivalent(with: event))
        window.sendEvent(event)
        XCTAssertEqual(workspace.selectedTabID, b.id)
        window.sendEvent(key(window, flags: [], type: .keyUp))
        XCTAssertFalse(window.hasTabSwitchPress(48))
    }

    func testClosingTabIsSkippedAndTransferContinuesWhenNavigating() async throws {
        let fixture = try TerminalFixture()
        addTeardownBlock { await fixture.cleanup() }
        let workspace = try workspace(), window = try window(workspace)
        let a = try open(workspace, "A")
        attach(fixture.session, to: workspace)
        let b = try open(workspace, "B")
        try await fixture.local()
        let port = try fixture.startServer(); try await Task.sleep(for: .milliseconds(200))
        fixture.type(fixture.connectCommand(port: port)); try await fixture.wait { fixture.session.state == .connected }
        let header = ZCodec.header(ZHeader(.rqinit)).map { String(format: "\\%03o", $0) }.joined()
        fixture.type("stty raw -echo; printf '\(header)'; sleep 10\r")
        try await fixture.wait { fixture.session.isTransferring }
        let generation = fixture.session.inputGeneration
        workspace.select(a.id); try press(workspace)
        XCTAssertEqual(workspace.selectedTabID, fixture.session.id)
        XCTAssertTrue(window.firstResponder === fixture.session.terminal)
        try press(workspace); XCTAssertEqual(workspace.selectedTabID, b.id)
        XCTAssertTrue(fixture.session.isTransferring); XCTAssertEqual(fixture.session.inputGeneration, generation)
        let changed = fixture.session.onChanged
        defer { fixture.session.onChanged = changed }
        var checkedClosing = false
        fixture.session.onChanged = { [weak workspace, weak session = fixture.session] in
            changed?()
            guard !checkedClosing, let workspace, session?.state == .closing else { return }
            checkedClosing = true
            workspace.select(a.id); workspace.selectWindowRelative(1)
            XCTAssertEqual(workspace.selectedTabID, b.id)
        }
        fixture.session.close()
        XCTAssertTrue(checkedClosing)
    }
}
