import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import Docklark

@MainActor
final class TerminalSearchPresentationTests: XCTestCase {
    private func expectTrue(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(value, file: file, line: line) }
    private func workspace() throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaultsName = "Docklark.InlineSearchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false,
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        addTeardownBlock { @MainActor in
            workspace.window?.close(); defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        workspace.showWindow(nil)
        return workspace
    }
    @discardableResult
    private func add(_ name: String, to workspace: SessionWindowController, text: String = "target target\r\n") -> SSHSession {
        workspace.open(ConnectionProfile(name: name, host: "example.invalid", username: "offline"), startImmediately: false)
        let session = workspace.selected!
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        session.terminal.suspendsRenderingWhenNotVisible = false
        session.terminal.feed(text: text)
        return session
    }
    private func key(_ window: NSWindow, flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 1, windowNumber: window.windowNumber, context: nil,
            characters: flags.contains(.control) ? "\u{06}" : "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
    }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }
    private func finder(_ workspace: SessionWindowController) throws -> TerminalSearchController {
        workspace.showSearch()
        return try XCTUnwrap(workspace.searchController)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testShortcutsChoosePresentationAndPreserveControlF() throws {
        let workspace = try workspace(), session = add("A", to: workspace)
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow)
        window.makeFirstResponder(session.terminal)
        XCTAssertFalse(window.routeShortcut(try key(window, flags: .command), isKeyWindow: false))
        XCTAssertNil(workspace.searchController)
        XCTAssertFalse(window.routeShortcut(try key(window, flags: .control), isKeyWindow: true))
        XCTAssertNil(workspace.searchController)
        XCTAssertTrue(window.routeShortcut(try key(window, flags: .command), isKeyWindow: true))
        let finder = try XCTUnwrap(workspace.searchController)
        XCTAssertEqual(finder.presentation, .inline); XCTAssertFalse(finder.window!.isVisible)
        finder.query.stringValue = "kept"
        XCTAssertTrue(window.routeShortcut(try key(window, flags: [.control, .shift]), isKeyWindow: true))
        XCTAssertEqual(finder.presentation, .detached); XCTAssertTrue(finder.window!.isVisible)
        XCTAssertEqual(finder.query.stringValue, "kept")
        XCTAssertTrue(finder.routeShortcut(try key(finder.window!, flags: .command), in: finder.window!))
        XCTAssertEqual(finder.presentation, .inline); XCTAssertFalse(finder.window!.isVisible)
        XCTAssertTrue(window.routeShortcut(try key(window, flags: .command), isKeyWindow: true))
        XCTAssertEqual(finder.presentation, .inline)
        workspace.focusComposer()
        XCTAssertFalse(window.routeShortcut(try key(window, flags: [.control, .shift]), isKeyWindow: true))
    }

    func testContextMenuUsesItsOwnSessionAndOpensDetachedWindow() throws {
        let workspace = try workspace(), a = add("A", to: workspace), b = add("B", to: workspace)
        let menu = a.terminal.makeContextMenu()
        let item = try XCTUnwrap(menu.items.first { $0.title == L10n.text("common.find") })
        XCTAssertEqual(workspace.selected?.id, b.id)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(workspace.selected?.id, a.id)
        XCTAssertEqual(workspace.searchController?.presentation, .detached)
        XCTAssertTrue(workspace.searchController?.window?.isVisible == true)
    }

    func testSwitchingPresentationPreservesOptionsCursorHighlightsAndQuery() async throws {
        let workspace = try workspace(), session = add("A", to: workspace)
        let finder = try finder(workspace)
        finder.query.stringValue = "target"; finder.caseSensitive.state = .on; finder.regex.state = .on
        finder.scope.selectItem(at: 1); finder.wrap.state = .off
        expectTrue(await finder.find(backward: false))
        let before = session.terminal.terminalDimensions
        finder.inlineBar.expand.performClick(nil)
        XCTAssertEqual(finder.presentation, .detached)
        finder.present(prefill: "must not replace", presentation: .inline)
        expectTrue(await finder.refreshMatches())
        XCTAssertEqual(finder.query.stringValue, "target")
        XCTAssertEqual(finder.currentMatch?.index, 0); XCTAssertEqual(finder.currentMatch?.id, session.id)
        XCTAssertEqual(finder.scope.indexOfSelectedItem, 1); XCTAssertEqual(finder.caseSensitive.state, .on)
        XCTAssertEqual(finder.regex.state, .on); XCTAssertEqual(finder.wrap.state, .off)
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 2)
        XCTAssertEqual(session.terminal.terminalDimensions.cols, before.cols)
        XCTAssertEqual(session.terminal.terminalDimensions.rows, before.rows)
        XCTAssertEqual(finder.inlineBar.scopeLabel.stringValue, L10n.text("terminal_search_controller.scope_all"))
        finder.dismiss(); finder.present(prefill: "replacement", presentation: .inline)
        XCTAssertEqual(finder.query.stringValue, "replacement")
        finder.dismiss(); finder.present(prefill: "not\na single line", presentation: .inline)
        XCTAssertEqual(finder.query.stringValue, "replacement")
    }

    func testInlineOverlayDoesNotResizeOrInterceptTerminalAndSurvivesRefresh() throws {
        let workspace = try workspace(), session = add("A", to: workspace)
        let window = try XCTUnwrap(workspace.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let dimensions = session.terminal.terminalDimensions
        let finder = try finder(workspace), pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(finder.inlineBar.superview === pane.searchOverlay)
        XCTAssertLessThanOrEqual(finder.inlineBar.bounds.width, 520)
        XCTAssertTrue(pane.searchOverlay.bounds.contains(finder.inlineBar.frame))
        let blank = pane.searchOverlay.convert(NSPoint(x: 2, y: 2), to: pane.searchOverlay.superview)
        XCTAssertNil(pane.searchOverlay.hitTest(blank))
        pane.refresh(); window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(finder.inlineBar.superview === pane.searchOverlay)
        XCTAssertEqual(session.terminal.terminalDimensions.cols, dimensions.cols)
        XCTAssertEqual(session.terminal.terminalDimensions.rows, dimensions.rows)
        finder.dismiss(); window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(session.terminal.terminalDimensions.rows, dimensions.rows)
    }

    func testNarrowOverlayKeepsQueryExpandCloseInsideBounds() throws {
        let bar = TerminalSearchBarView(frame: .zero), overlay = TerminalSearchOverlayView()
        let input = NSSearchField(); pin(input, to: bar.queryHost)
        overlay.install(bar)
        for width in [540.0, 410, 310, 240, 150] {
            overlay.frame = NSRect(x: 0, y: 0, width: width, height: 34)
            overlay.needsLayout = true; overlay.layoutSubtreeIfNeeded(); bar.layoutSubtreeIfNeeded()
            XCTAssertTrue(overlay.bounds.contains(bar.frame))
            for child in [bar.queryHost, bar.expand, bar.close] {
                XCTAssertFalse(child.isHidden); XCTAssertTrue(bar.bounds.contains(child.frame))
                XCTAssertGreaterThan(child.frame.width, 20)
            }
            XCTAssertLessThanOrEqual(bar.queryHost.frame.maxX, bar.expand.frame.minX)
        }
        XCTAssertTrue(bar.previous.isHidden); XCTAssertTrue(bar.next.isHidden); XCTAssertTrue(bar.status.isHidden)
    }

    func testAllTabsNavigationMovesInlineBarAndRetainsFieldFocus() async throws {
        let workspace = try workspace(), a = add("A", to: workspace), b = add("B", to: workspace, text: "target\r\n")
        let firstPane = workspace.layout.activePane
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: firstPane, edge: .right))
        workspace.select(a.id)
        let finder = try finder(workspace)
        finder.query.stringValue = "target"; finder.scope.selectItem(at: 1)
        expectTrue(await finder.find(backward: false)); expectTrue(await finder.find(backward: false))
        expectTrue(await finder.find(backward: false))
        XCTAssertEqual(workspace.selected?.id, b.id); XCTAssertEqual(finder.matchCount, 3)
        XCTAssertEqual(finder.currentMatch?.id, b.id)
        XCTAssertTrue(finder.inlineBar.superview === workspace.panes[workspace.layout.activePane]?.searchOverlay)
        XCTAssertNotNil(finder.query.currentEditor())
        finder.scope.selectItem(at: 0); workspace.select(a.id); expectTrue(await finder.refreshMatches())
        XCTAssertEqual(finder.matchCount, 2); XCTAssertEqual(b.terminal.searchHighlightSummary.total, 0)
        workspace.addHomeTab(); XCTAssertNil(finder.inlineBar.superview)
        workspace.select(a.id)
        XCTAssertTrue(finder.inlineBar.superview === workspace.panes[workspace.layout.activePane]?.searchOverlay)
        XCTAssertEqual(finder.query.stringValue, "target")
    }

    func testClosePoliciesCancelQueuedNavigationAndOwnerShutdownClearsRetainedHighlights() async throws {
        let workspace = try workspace(), session = add("A", to: workspace)
        let finder = try finder(workspace)
        finder.query.stringValue = "target"; expectTrue(await finder.find(backward: false))
        finder.navigate(backward: false); finder.dismiss()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(finder.presentation, .hidden); XCTAssertEqual(finder.matchCount, 0)
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 0)
        finder.present(prefill: nil, presentation: .inline); finder.clearOnClose.state = .off
        expectTrue(await finder.refreshMatches()); finder.dismiss()
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 2)
        session.terminal.feed(text: "target\r\n"); finder.outputChanged()
        try await wait { finder.matchCount == 3 }
        workspace.window?.close()
        session.terminal.feed(text: "target\r\n"); finder.outputChanged()
        finder.present(prefill: nil, presentation: .inline)
        XCTAssertEqual(finder.presentation, .hidden); XCTAssertNil(finder.inlineBar.superview)
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 0)
        XCTAssertEqual(finder.matchCount, 0)
    }

    func testClosingDuringSnapshotCannotRepaintStaleResults() async throws {
        let workspace = try workspace(), session = add("A", to: workspace, text: String(repeating: "target target\r\n", count: 2000))
        let finder = try finder(workspace); finder.query.stringValue = "target"
        let task = Task { await finder.refreshMatches() }
        await Task.yield(); finder.dismiss(); _ = await task.value
        XCTAssertEqual(finder.presentation, .hidden); XCTAssertEqual(finder.matchCount, 0)
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 0)
    }

    func testNativeFindActionsUseSharedControllerWithoutVendorBarOrClipboardChanges() async throws {
        let workspace = try workspace(), session = add("A", to: workspace)
        let clipboard = NSPasteboard.general.changeCount, findClipboard = NSPasteboard(name: .find).changeCount
        let item = NSMenuItem(); item.tag = NSTextFinder.Action.showFindInterface.rawValue
        session.terminal.performTextFinderAction(item)
        let finder = try XCTUnwrap(workspace.searchController)
        finder.query.stringValue = "target"; expectTrue(await finder.refreshMatches())
        item.tag = NSTextFinder.Action.nextMatch.rawValue; session.terminal.performTextFinderAction(item)
        try await wait { finder.currentMatch?.index == 0 }
        item.tag = Int(NSFindPanelAction.next.rawValue); session.terminal.performFindPanelAction(item)
        try await wait { finder.currentMatch?.index == 1 }
        item.tag = Int(NSFindPanelAction.previous.rawValue); session.terminal.performFindPanelAction(item)
        try await wait { finder.currentMatch?.index == 0 }
        XCTAssertFalse(descendants(session.terminal).contains { $0 is NSSearchField })
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard)
        XCTAssertEqual(NSPasteboard(name: .find).changeCount, findClipboard)
        item.tag = NSTextFinder.Action.hideFindInterface.rawValue; session.terminal.performTextFinderAction(item)
        XCTAssertEqual(finder.presentation, .hidden)
    }

    func testEscapeAndReturnRespectIMEAndDoNotSendTerminalInput() async throws {
        let workspace = try workspace(), session = add("A", to: workspace)
        let finder = try finder(workspace); finder.query.stringValue = "target"
        let editor = try XCTUnwrap(finder.query.currentEditor() as? NSTextView)
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertFalse(finder.control(finder.query, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertFalse(finder.control(finder.query, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(finder.presentation, .inline)
        editor.unmarkText(); finder.query.stringValue = "target"
        XCTAssertTrue(finder.control(finder.query, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await wait { finder.currentMatch?.index == 0 }
        XCTAssertTrue(finder.control(finder.query, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(finder.presentation, .hidden)
        XCTAssertTrue(workspace.window?.firstResponder === session.terminal)
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 0)
    }

    func testWindowRoutesReturnShiftReturnAndEscapeOnlyForSearchField() async throws {
        let workspace = try workspace(), session = add("A", to: workspace)
        let finder = try finder(workspace); finder.query.stringValue = "target"
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow)
        func event(_ code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: TimeInterval(code) + Double(flags.rawValue), windowNumber: window.windowNumber, context: nil,
                characters: code == 53 ? "\u{1b}" : "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code))
        }
        XCTAssertTrue(window.routeShortcut(try event(36), isKeyWindow: true))
        try await wait { finder.currentMatch?.index == 0 }
        XCTAssertTrue(window.routeShortcut(try event(76), isKeyWindow: true))
        try await wait { finder.currentMatch?.index == 1 }
        XCTAssertTrue(window.routeShortcut(try event(36, flags: .shift), isKeyWindow: true))
        try await wait { finder.currentMatch?.index == 0 }
        let editor = try XCTUnwrap(finder.query.currentEditor() as? NSTextView)
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(window.routeShortcut(try event(36), isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(try event(53), isKeyWindow: true))
        editor.unmarkText()
        XCTAssertTrue(window.routeShortcut(try event(53), isKeyWindow: true))
        XCTAssertEqual(finder.presentation, .hidden)
        XCTAssertTrue(window.firstResponder === session.terminal)
        XCTAssertFalse(window.routeShortcut(try event(36), isKeyWindow: true))
        XCTAssertFalse(window.routeShortcut(try event(53), isKeyWindow: true))
    }

    func testInvalidRegexAndNoMatchesAreVisibleInInlineStatus() async throws {
        let workspace = try workspace(); add("A", to: workspace)
        let finder = try finder(workspace)
        finder.query.stringValue = "["; finder.regex.state = .on
        _ = await finder.refreshMatches()
        XCTAssertEqual(finder.inlineBar.status.stringValue, L10n.text("terminal_search_controller.regex_error"))
        XCTAssertFalse(finder.inlineBar.status.toolTip?.isEmpty ?? true)
        finder.query.stringValue = "absent"; finder.regex.state = .off
        _ = await finder.refreshMatches()
        XCTAssertEqual(finder.inlineBar.status.stringValue, L10n.text("terminal_search_controller.no_results"))
        finder.query.stringValue = "target"; expectTrue(await finder.find(backward: false))
        XCTAssertEqual(finder.inlineBar.status.stringValue, "1 / 2")
        finder.wrap.state = .off; _ = await finder.find(backward: true)
        XCTAssertEqual(finder.inlineBar.status.stringValue, L10n.text("terminal_search_controller.boundary"))
    }

    func testMovingSessionRemovesSourceHighlightsAndRebindsFindEntry() async throws {
        let source = try workspace(), target = try workspace()
        let session = add("Move", to: source); add("Keep", to: source); add("Destination", to: target)
        source.select(session.id)
        let finder = try finder(source); finder.query.stringValue = "target"
        expectTrue(await finder.find(backward: false))
        XCTAssertTrue(SessionMoveCoordinator.shared.move(session.id, from: source, to: target, pane: target.layout.activePane))
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 0)
        session.terminal.onFind?(.present(.inline))
        XCTAssertEqual(target.selected?.id, session.id)
        XCTAssertTrue(target.searchController?.inlineBar.superview === target.panes[target.layout.activePane]?.searchOverlay)
        XCTAssertTrue(finder.inlineBar.superview === source.panes[source.layout.activePane]?.searchOverlay)
    }

    func testManySearchFieldsPreserveFocusAndBoundsWhenDocking() async throws {
        let workspace = try workspace()
        let session = add("应用日志", to: workspace, text:
            "  14:52:03    异常    192.0.2.17    请求超时\r\n" +
            "  14:52:04    正常    192.0.2.23    响应成功\r\n" +
            "  14:52:05    异常    192.0.2.23    连接中断\r\n" +
            "  14:52:06    重试    192.0.2.17    正在重连\r\n")
        let window = try XCTUnwrap(workspace.window)
        window.setContentSize(NSSize(width: 1100, height: 640))
        let finder = try finder(workspace)
        finder.query.stringValue = "异常"
        finder.fields.add.performClick(nil)
        finder.query.stringValue = "192.0.2.17"
        expectTrue(await finder.refreshMatches())
        window.contentView?.layoutSubtreeIfNeeded()
        try await capture(window, name: "multi-inline")
        finder.inlineBar.expand.performClick(nil)
        let panel = try XCTUnwrap(finder.window)
        try await capture(panel, name: "multi-window")
        let dimensions = session.terminal.terminalDimensions
        for index in 2..<SearchColorSettings.slotCount {
            finder.fields.add.performClick(nil)
            finder.query.stringValue = "extra-\(index)"
        }
        XCTAssertFalse(finder.fields.add.isEnabled)
        XCTAssertEqual(finder.fields.entries.count, SearchColorSettings.slotCount)
        XCTAssertTrue(finder.fields.entries.last?.field === finder.query)
        panel.contentView?.layoutSubtreeIfNeeded()
        func checkLayout() {
            let fields = finder.fields
            for entry in fields.entries {
                XCTAssertTrue(fields.bounds.contains(entry.field.frame))
                XCTAssertGreaterThan(entry.field.bounds.width, 30)
                XCTAssertFalse(entry.field.frame.intersects(entry.remove.frame))
            }
            for (upper, lower) in zip(fields.entries, fields.entries.dropFirst()) {
                XCTAssertGreaterThanOrEqual(upper.field.frame.minY, lower.field.frame.maxY)
            }
        }
        checkLayout()
        finder.present(prefill: nil, presentation: .inline)
        window.contentView?.layoutSubtreeIfNeeded()
        checkLayout()
        XCTAssertTrue(finder.fields.entries.last?.field === finder.query)
        XCTAssertEqual(dimensions.rows, session.terminal.terminalDimensions.rows)
        XCTAssertEqual(dimensions.cols, session.terminal.terminalDimensions.cols)
        finder.fields.entries[2].remove.performClick(nil)
        XCTAssertTrue(finder.fields.add.isEnabled)
        finder.fields.add.performClick(nil)
        XCTAssertEqual(finder.fields.entries.last?.slot, 2)
        XCTAssertTrue(finder.query.stringValue.isEmpty)
        finder.dismiss()
    }

    func testLocalizedLayoutsAndNativeEvidence() async throws {
        let workspace = try workspace()
        let a = add("Offline A", to: workspace, text: "DOCKLARK · OFFLINE SEARCH PREVIEW\r\n\r\nserver-01 target ready\r\nserver-02 target ready\r\n中文 target 匹配\r\n")
        let b = add("Offline B", to: workspace, text: "DOCKLARK · OFFLINE SEARCH PREVIEW\r\n\r\nsecond tab target\r\n")
        let window = try XCTUnwrap(workspace.window)
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(), store: workspace.store,
            windows: { [weak workspace] in workspace.map { [$0] } ?? [] }, newWindow: {}, manageConnections: {},
            manageCommands: {}, showHelp: {}, showAbout: {})
        menus.installMenuRow(in: workspace)
        window.setContentSize(NSSize(width: 1100, height: 680)); workspace.select(a.id)
        let finder = try finder(workspace); finder.query.stringValue = "target"; finder.scope.selectItem(at: 1)
        expectTrue(await finder.find(backward: false))
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            window.appearance = NSAppearance(named: appearance); finder.window?.appearance = NSAppearance(named: appearance)
            finder.present(prefill: nil, presentation: .inline); window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(finder.query.bounds.width, 120)
            try await capture(window, name: "inline-" + name)
            finder.present(prefill: nil, presentation: .detached)
            let panel = try XCTUnwrap(finder.window); panel.contentView?.layoutSubtreeIfNeeded()
            for button in descendants(panel.contentView!).compactMap({ $0 as? NSButton }) {
                XCTAssertGreaterThanOrEqual(button.bounds.width + 1, button.intrinsicContentSize.width, button.title)
            }
            try await capture(panel, name: "window-" + name)
        }
        finder.present(prefill: nil, presentation: .inline)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: workspace.layout.activePane, edge: .right))
        workspace.select(b.id)
        window.contentView?.layoutSubtreeIfNeeded()
        let split = try XCTUnwrap(descendants(workspace.layoutContainer).compactMap { $0 as? NSSplitView }.first)
        split.setPosition(split.bounds.width - 230, ofDividerAt: 0)
        window.contentView?.layoutSubtreeIfNeeded()
        // NSSplitView and the terminal commit grid changes on the next render turn.
        try await Task.sleep(for: .milliseconds(100))
        window.contentView?.layoutSubtreeIfNeeded()
        expectTrue(await finder.find(backward: false))
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            window.appearance = NSAppearance(named: appearance)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertLessThan(finder.inlineBar.bounds.width, 250)
            XCTAssertGreaterThan(finder.query.bounds.width, 40)
            XCTAssertTrue(finder.inlineBar.previous.isHidden)
            try await capture(window, name: "narrow-" + name)
        }
    }

    private func capture(_ window: NSWindow, name: String) async throws {
        guard let path = UITestEvidence.directory else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        window.makeKeyAndOrderFront(nil); window.contentView?.layoutSubtreeIfNeeded(); window.contentView?.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l\(window.windowNumber)", directory.appendingPathComponent(name + "-" + L10n.language.rawValue + ".png").path]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
