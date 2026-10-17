import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class CompactWorkspaceTests: XCTestCase {
    private func workspace() throws -> SessionWindowController {
        _ = NSApplication.shared
        let name = "Docklark.CompactTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            colors: TerminalColorSettings(defaults: defaults), opacity: WindowOpacitySettings(defaults: defaults),
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(defaults: defaults), store: store,
            windows: { [weak workspace] in workspace.map { [$0] } ?? [] }, newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        workspace.installCommandToolbar(menus: menus); workspace.showWindow(nil)
        addTeardownBlock { @MainActor in
            workspace.sessions.forEach { $0.close() }
            for _ in 0..<150 where workspace.hasRunningSession { try? await Task.sleep(for: .milliseconds(20)) }
            workspace.window?.close(); defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        return workspace
    }
    private func open(_ workspace: SessionWindowController, index: Int = 1) throws -> SSHSession {
        workspace.open(ConnectionProfile(name: "服务器 \(index)", host: "example.invalid", username: "offline"), startImmediately: false)
        return try XCTUnwrap(workspace.selected)
    }
    private func settle(_ workspace: SessionWindowController) async throws {
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func capture(_ workspace: SessionWindowController, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let window = workspace.window else { return }
        window.contentView?.layoutSubtreeIfNeeded(); window.contentView?.displayIfNeeded()
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory.appendingPathComponent(name + ".png").path]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }
    func testAllRowsRemainAccessibleAtFifteenColumnsAndTwoRows() async throws {
        let workspace = try workspace(), session = try open(workspace), window = try XCTUnwrap(workspace.window)
        XCTAssertTrue(workspace.store.upsert(QuickCommand(name: "演示命令", text: "echo demo")))
        let before = session.terminal.terminalDimensions, generation = session.inputGeneration
        let minimum = session.terminal.getOptimalFrameSize(cols: 15, rows: 2)
        XCTAssertEqual(session.terminal.terminalDimensions.cols, before.cols)
        XCTAssertGreaterThan(minimum.width, 0)
        window.setContentSize(window.contentMinSize); try await settle(workspace)
        XCTAssertEqual(session.terminal.terminalDimensions.cols, 15)
        XCTAssertEqual(session.terminal.terminalDimensions.rows, 2)
        XCTAssertEqual(session.inputGeneration, generation)
        XCTAssertLessThan(window.contentMinSize.width, 200); XCTAssertLessThan(window.contentMinSize.height, 300)
        XCTAssertFalse(workspace.commandToolbarHost.isHidden); XCTAssertFalse(workspace.commandController.view.isHidden)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        XCTAssertFalse(pane.tabBar.isHidden); XCTAssertFalse(pane.monitorOverflow.isHiddenOrHasHiddenAncestor)
        for overflow in [workspace.commandController.toolsOverflow!, workspace.commandController.inputOverflow!, pane.monitorOverflow!] {
            XCTAssertTrue(overflow.canScrollHorizontally)
            overflow.scrollHorizontally(by: 100000); XCTAssertGreaterThan(overflow.contentView.bounds.minX, 0)
            overflow.scrollHorizontally(by: -100000); XCTAssertEqual(overflow.contentView.bounds.minX, 0)
        }
        workspace.focusComposer(); try await settle(workspace)
        XCTAssertTrue(window.firstResponder === workspace.commandController.composer)
        XCTAssertGreaterThan(workspace.commandController.composer.visibleRect.width, 0)
        let send = try XCTUnwrap(descendants(workspace.commandController.view).compactMap { $0 as? NSButton }.first { $0.title == L10n.text("common.send") })
        XCTAssertTrue(window.makeFirstResponder(send)); XCTAssertGreaterThan(send.visibleRect.width, 0)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance); try await settle(workspace)
            try capture(workspace, name: "compact-\(appearance == .aqua ? "light" : "dark")")
        }
        window.setContentSize(NSSize(width: 1000, height: 700)); try await settle(workspace)
        XCTAssertFalse(workspace.commandController.inputOverflow.canScrollHorizontally)
        XCTAssertFalse(workspace.commandController.toolsOverflow.canScrollHorizontally)
    }
    func testQuickConnectRemainsReachableInTinyWindow() async throws {
        let workspace = try workspace(), window = try XCTUnwrap(workspace.window)
        let home = try XCTUnwrap(workspace.selectedTabID.flatMap { workspace.tab($0)?.home })
        window.setContentSize(window.contentMinSize); try await settle(workspace)
        let scroll = try XCTUnwrap(home.addressField.enclosingScrollView)
        XCTAssertTrue(scroll.hasHorizontalScroller); XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).bounds.width, scroll.contentView.bounds.width)
        home.focus(); try await settle(workspace)
        XCTAssertGreaterThan(home.addressField.visibleRect.width, 0)
        home.addressField.stringValue = "tester@example.invalid"
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(home.addressField.action), to: home.addressField.target, from: home.addressField))
        XCTAssertEqual(workspace.selected?.configuration.host, "example.invalid")
        XCTAssertEqual(workspace.selected?.configuration.username, "tester")
    }
    func testNestedCommandScrollingHandsOffAtOuterBoundary() async throws {
        let workspace = try workspace(); _ = try open(workspace)
        for index in 1...20 { XCTAssertTrue(workspace.store.upsert(QuickCommand(name: "命令 \(index)", text: "echo \(index)"))) }
        let window = try XCTUnwrap(workspace.window)
        window.setContentSize(window.contentMinSize); try await settle(workspace)
        let outer = try XCTUnwrap(workspace.commandController.toolsOverflow)
        let inner = try XCTUnwrap(descendants(workspace.commandController.view).compactMap { $0 as? HorizontalBar }.first)
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        outer.scrollHorizontally(by: 100000); let edge = outer.contentView.bounds.minX
        inner.scrollWheel(with: event)
        XCTAssertEqual(outer.contentView.bounds.minX, edge); XCTAssertGreaterThan(inner.contentView.bounds.minX, 0)
        let offset = inner.contentView.bounds.minX
        outer.scrollHorizontally(by: -100000); inner.scrollWheel(with: event)
        XCTAssertGreaterThan(outer.contentView.bounds.minX, 0); XCTAssertEqual(inner.contentView.bounds.minX, offset)
        let scope = workspace.commandController.scopePicker, selection = scope.indexOfSelectedItem
        let input = try XCTUnwrap(workspace.commandController.inputOverflow)
        input.scrollHorizontally(by: -100000); scope.scrollWheel(with: event)
        XCTAssertGreaterThan(input.contentView.bounds.minX, 0); XCTAssertEqual(scope.indexOfSelectedItem, selection)
    }
    func testNestedSplitsUseGridMinimumsAndRespondToFontAndVisibilityChanges() async throws {
        let workspace = try workspace(), a = try open(workspace), b = try open(workspace, index: 2), c = try open(workspace, index: 3)
        let window = try XCTUnwrap(workspace.window)
        try await settle(workspace)
        workspace.splitTab(b.id, edge: .right); workspace.select(a.id); workspace.splitTab(c.id, edge: .bottom)
        XCTAssertEqual(workspace.panes.count, 3)
        window.setContentSize(window.contentMinSize); try await settle(workspace)
        try capture(workspace, name: "nested-minimum-grid")
        for session in [a, b, c] {
            let pane = workspace.layout.containing(session.id).flatMap { workspace.panes[$0.id] }
            XCTAssertGreaterThanOrEqual(session.terminal.terminalDimensions.cols, 15,
                "window=\(window.contentMinSize), pane=\(String(describing: pane?.view.frame)), terminal=\(session.terminal.frame), switcher=\(String(describing: pane?.statusAccessory.sessionsButton.title)), splits=\(descendants(workspace.layoutContainer).compactMap { ($0 as? NSSplitView)?.frame })")
            XCTAssertGreaterThanOrEqual(session.terminal.terminalDimensions.rows, 2)
        }
        let oldMinimum = window.contentMinSize
        a.terminal.font = .monospacedSystemFont(ofSize: 22, weight: .regular); try await settle(workspace)
        XCTAssertGreaterThan(window.contentMinSize.width, oldMinimum.width)
        XCTAssertGreaterThan(window.contentMinSize.height, oldMinimum.height)
        let full = window.contentMinSize
        workspace.viewPreferences.setVisible(.monitor, false); workspace.viewPreferences.setVisible(.tabs, false)
        try await settle(workspace); XCTAssertLessThan(window.contentMinSize.height, full.height)
        window.setContentSize(NSSize(width: 1000, height: 700)); try await settle(workspace)
        XCTAssertTrue(workspace.canArrange(.grid)); workspace.arrange(.grid)
        XCTAssertEqual(Set(workspace.sessions.map(\.id)), Set([a.id, b.id, c.id]))
    }
    func testTabWheelRoutesThroughChildrenAndHoverTracksStationaryPointer() async throws {
        let workspace = try workspace(), first = try open(workspace)
        for index in 2...10 { _ = try open(workspace, index: index) }
        workspace.window?.setContentSize(NSSize(width: 600, height: 500)); try await settle(workspace)
        workspace.focusSelected()
        let focus = workspace.window?.firstResponder, selected = workspace.selectedTabID
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane]), bar = pane.tabBar
        let tab = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == first.id })
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        for target in [tab as NSView, tab.closeButton, bar.row] {
            bar.scrollHorizontally(by: -100000); target.scrollWheel(with: event)
            XCTAssertGreaterThan(bar.contentView.bounds.minX, 0)
        }
        XCTAssertEqual(workspace.selectedTabID, selected); XCTAssertTrue(workspace.window?.firstResponder === focus)
        bar.scrollHorizontally(by: -100000)
        let point = tab.convert(NSPoint(x: 20, y: 12), to: nil), base = tab.fillColor
        let dotColor = tab.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        bar.hoverLocation = { _ in point }; tab.mouseEntered(with: NSEvent())
        XCTAssertTrue(tab.hoverFeedback.isHovered); XCTAssertNotEqual(tab.fillColor, base)
        XCTAssertEqual(tab.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, dotColor)
        let next = pane.tabButtons[1]
        bar.scrollHorizontally(by: next.frame.minX - tab.frame.minX)
        XCTAssertFalse(tab.hoverFeedback.isHovered); XCTAssertTrue(next.hoverFeedback.isHovered)
        workspace.setTabColor(0x64B5F6, for: next.sessionID); try await settle(workspace)
        XCTAssertFalse(next.hoverFeedback.isHovered)
        XCTAssertEqual(pane.tabButtons.filter { $0.hoverFeedback.isHovered }.count, 1)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            workspace.window?.appearance = NSAppearance(named: appearance); try await settle(workspace)
            try capture(workspace, name: "tab-hover-\(appearance == .aqua ? "light" : "dark")")
        }
        bar.hoverLocation = { _ in NSPoint(x: -100, y: -100) }; bar.reconcileButtonHover()
        XCTAssertFalse(pane.tabButtons.contains { $0.hoverFeedback.isHovered })
    }
    func testLoopbackSSHReportsTinyGridAndKeepsFiveThousandCatLines() async throws {
        let f = try TerminalFixture(); addTeardownBlock { await f.cleanup() }
        try await f.local()
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        let workspace = try workspace(), window = try XCTUnwrap(workspace.window)
        var layout = workspace.layout; layout.insert(f.session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(f.session))
        window.setContentSize(window.contentMinSize); try await settle(workspace)
        let dimensionsFile = f.directory.appendingPathComponent("tiny-size")
        f.type("stty size > \(SessionBridge.shellQuote(dimensionsFile.path))\r")
        // Shell redirection creates the file before stty writes its result.
        try await f.wait { (try? String(contentsOf: dimensionsFile, encoding: .utf8).hasSuffix("\n")) == true }
        XCTAssertEqual(try String(contentsOf: dimensionsFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "2 15")
        let file = f.directory.appendingPathComponent("history.txt")
        try (0..<5000).map { String(format: "CAT_%05d\n", $0) }.joined().write(to: file, atomically: true, encoding: .utf8)
        let generation = f.session.inputGeneration
        f.type("cat \(SessionBridge.shellQuote(file.path))\r")
        try await f.wait({ f.output.contains("CAT_04999") }, timeout: 15)
        XCTAssertTrue(f.output.contains("CAT_00000")); XCTAssertEqual(f.session.inputGeneration, generation)
        XCTAssertEqual(f.session.state, .connected)
    }
}
