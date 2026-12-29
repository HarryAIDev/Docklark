import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import Docklark

@MainActor
final class SearchAndLayoutTests: XCTestCase {
    private func expectTrue(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(value, file: file, line: line) }
    private func expectFalse(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertFalse(value, file: file, line: line) }
    private func makeWorkspace() throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, recents: RecentConnectionsStore(persists: false))
        addTeardownBlock { @MainActor in workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        workspace.showWindow(nil); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        return workspace
    }
    /// Layout tests need a known canvas, not the CI runner's virtual display.
    /// Only these fixtures drop the title bar: AppKit constrains titled windows
    /// to the screen when ordered/resized. Production windows are unchanged.
    private func setLayoutCanvas(_ workspace: SessionWindowController, width: CGFloat = 1280, height: CGFloat = 820) throws {
        let window = try XCTUnwrap(workspace.window)
        window.styleMask.remove(.titled)
        window.setContentSize(NSSize(width: width, height: height))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.contentView!.bounds.width, width, accuracy: 1)
        XCTAssertEqual(window.contentView!.bounds.height, height, accuracy: 1)
    }
    @discardableResult
    private func add(_ name: String, to workspace: SessionWindowController, text: String = "") -> SSHSession {
        workspace.open(ConnectionProfile(name: name, host: "example.invalid", username: "offline"), startImmediately: false)
        let session = workspace.selected!
        session.terminal.suspendsRenderingWhenNotVisible = false
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        session.terminal.feed(text: text)
        return session
    }
    private func settle(_ workspace: SessionWindowController? = nil) async throws {
        workspace?.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        workspace?.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        for terminal in descendants(view).compactMap({ $0 as? TerminalView }) { terminal.frameTick() }
        view.displayIfNeeded()
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width),
            pixelsHigh: Int(view.bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        view.cacheDisplay(in: view.bounds, to: image); return image
    }
    private func capture(_ window: NSWindow?, name: String) throws {
        guard let root = window?.contentView, let directory = UITestEvidence.directory else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let data = try XCTUnwrap(try bitmap(root).representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
    }
    private func colorPixels(_ color: NSColor, in bitmap: NSBitmapImageRep) -> Int {
        let target = color.usingColorSpace(.sRGB)!
        var count = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(pixel.redComponent - target.redComponent) < 0.025 && abs(pixel.greenComponent - target.greenComponent) < 0.025 && abs(pixel.blueComponent - target.blueComponent) < 0.025 { count += 1 }
            }
        }
        return count
    }
    func testTypingHighlightsEveryMatchWithoutChangingViewportSelectionOrClipboard() async throws {
        let workspace = try makeWorkspace()
        let session = add("搜索示例", to: workspace, text: String(repeating: "target target target target\r\n", count: 300))
        try await settle(workspace)
        session.terminal.selectAll()
        let selection = session.terminal.getSelection(), scroll = session.terminal.terminalStateSnapshot().viewportRow
        let clipboard = NSPasteboard.general.changeCount
        let finder = TerminalSearchController(workspace: workspace)
        defer { finder.window?.close() }
        XCTAssertTrue(finder.query.sendsWholeSearchString)
        finder.query.stringValue = "target"
        finder.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        let deadline = ContinuousClock.now + .seconds(3)
        while finder.matchCount != 1200 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(finder.matchCount, 1200)
        XCTAssertNil(finder.currentMatch)
        // Cocoa may submit a search-cell action independently of an explicit Return key.
        finder.query.sendAction(finder.query.action!, to: finder.query.target)
        XCTAssertNil(finder.currentMatch)
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 1200)
        XCTAssertEqual(session.terminal.getSelection(), selection)
        XCTAssertEqual(session.terminal.terminalStateSnapshot().viewportRow, scroll)
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard)
        expectTrue(await finder.find(backward: false))
        XCTAssertEqual(session.terminal.getSelection(), selection)
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard)
        finder.query.stringValue = "["; finder.regex.state = .on
        expectFalse(await finder.refreshMatches())
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 0)
        finder.query.stringValue = ""; expectFalse(await finder.refreshMatches())
    }
    func testUnicodeSoftWrapAndStaleSnapshotsAfterOutputAndResize() async throws {
        let workspace = try makeWorkspace(); let session = add("Unicode", to: workspace)
        try await settle(workspace)
        let cols = session.terminal.terminalDimensions.cols
        session.terminal.feed(text: String(repeating: "x", count: cols - 2) + "中文😀tail\r\n中文😀tail\r\n")
        let snapshot = session.terminal.searchSnapshot("中文😀tail")
        XCTAssertEqual(snapshot.matches.count, 2, "cols=\(cols), matches=\(snapshot.matches), rows=\(session.terminal.terminalStateSnapshot().visibleRows.prefix(4))")
        XCTAssertGreaterThan(snapshot.matches[0].end.row, snapshot.matches[0].start.row)
        XCTAssertEqual(session.terminal.searchSnapshot("中文.*tail", options: SearchOptions(regex: true)).matches.count, 2)
        XCTAssertTrue(session.terminal.setSearchHighlights(snapshot, current: 0, palette: SearchColorSettings.shared.palette))
        session.terminal.feed(text: "more output\r\n")
        XCTAssertFalse(session.terminal.revealSearchMatch(snapshot, index: 0))
        XCTAssertFalse(session.terminal.setSearchHighlights(snapshot, current: 0, palette: SearchColorSettings.shared.palette))
        let beforeResize = session.terminal.searchSnapshot("中文")
        workspace.window?.setContentSize(NSSize(width: 960, height: 700)); try await settle(workspace)
        XCTAssertFalse(session.terminal.revealSearchMatch(beforeResize, index: 0))
        XCTAssertEqual(session.terminal.searchSnapshot("中文😀tail").matches.count, 2)
    }
    func testNormalFindWindowClosePolicyAndGlobalColorPersistence() async throws {
        let a = try makeWorkspace(), b = try makeWorkspace()
        let first = add("A", to: a, text: "hello hello\r\n"), second = add("B", to: b, text: "hello\r\n")
        try await settle()
        let suite = "DocklarkSearchTest-\(UUID())", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SearchColorSettings(defaults: defaults)
        let one = TerminalSearchController(workspace: a, colors: settings), two = TerminalSearchController(workspace: b, colors: settings)
        defer { one.window?.close(); two.window?.close() }
        XCTAssertEqual(one.window?.level, .normal); XCTAssertFalse(one.window is NSPanel)
        one.query.stringValue = "hello"; two.query.stringValue = "hello"
        one.present(prefill: nil); two.present(prefill: nil)
        settings.set(.systemPurple, current: false)
        await one.refreshMatches(); await two.refreshMatches()
        XCTAssertEqual(one.matchColor.color, two.matchColor.color)
        XCTAssertEqual(SearchColorSettings(defaults: defaults).matchRGB, settings.matchRGB)
        XCTAssertEqual(first.terminal.searchHighlightSummary.total, 2)
        one.clearOnClose.state = .off; one.window?.close()
        XCTAssertEqual(first.terminal.searchHighlightSummary.total, 2)
        two.window?.close(); XCTAssertEqual(second.terminal.searchHighlightSummary.total, 0)
        one.clearOnClose.state = .on; one.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(first.terminal.searchHighlightSummary.total, 0)
        settings.set(NSColor(srgbRed: -0.2, green: 1.4, blue: 0.5, alpha: 1), current: true)
        XCTAssertEqual(settings.currentRGB, 0x00FF80)
        settings.restoreDefaults(); XCTAssertEqual(settings.matchRGB, 0xFFD54F); XCTAssertEqual(settings.currentRGB, 0x00A6B2)
    }
    func testBothHighlightColorsActuallyRenderAndCurrentMatchMoves() async throws {
        let workspace = try makeWorkspace(); workspace.window?.appearance = NSAppearance(named: .darkAqua)
        let session = add("搜索高亮 · 离线演示", to: workspace, text: "Docklark 查找示例\r\n\r\nserver-01 target ready\r\nserver-02 target ready\r\nserver-03 target ready\r\n中文 target 匹配\r\n")
        try await settle(workspace)
        let settings = SearchColorSettings(defaults: UserDefaults(suiteName: "DocklarkRender-\(UUID())")!)
        let finder = TerminalSearchController(workspace: workspace, colors: settings)
        defer { finder.window?.close() }
        finder.query.stringValue = "target"; finder.present(prefill: nil)
        await finder.refreshMatches()
        XCTAssertEqual(finder.matchCount, 4); XCTAssertNil(finder.currentMatch)
        expectTrue(await finder.find(backward: false)); try await settle()
        let dark = try bitmap(session.terminal)
        XCTAssertGreaterThan(colorPixels(SearchColorSettings.color(0xFFD54F), in: dark), 30)
        XCTAssertGreaterThan(colorPixels(SearchColorSettings.color(0x00A6B2), in: dark), 20)
        try capture(workspace.window, name: "search-highlights-dark.png"); try capture(finder.window, name: "search-window.png")
        expectTrue(await finder.find(backward: false)); XCTAssertEqual(finder.currentMatch?.index, 1)
        expectTrue(await finder.find(backward: true)); XCTAssertEqual(finder.currentMatch?.index, 0)
        finder.wrap.state = .off; expectFalse(await finder.find(backward: true))
        workspace.window?.appearance = NSAppearance(named: .aqua); try await settle()
        try capture(workspace.window, name: "search-highlights-light.png")
    }
    func testMultipleKeywordsRenderIndependentlyAndKeepPositionsAcrossPresentations() async throws {
        let workspace = try makeWorkspace()
        let session = add("应用日志", to: workspace, text: """
        [10:20:30]  异常    192.0.2.17    请求超时\r
        [10:20:31]  正常    192.0.2.23    响应成功\r
        [10:20:32]  异常    192.0.2.23    连接中断\r
        [10:20:33]  重试    192.0.2.17    正在重连\r
        [10:20:34]  异常    192.0.2.17    请求超时\r

        """)
        try await settle(workspace)
        let suite = "DocklarkSearchTest-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SearchColorSettings(defaults: defaults)
        let finder = TerminalSearchController(workspace: workspace, colors: settings)
        defer { finder.shutdown() }
        finder.present(prefill: "异常", presentation: .inline)
        expectTrue(await finder.find(backward: false))
        let first = finder.query
        let dimensions = session.terminal.terminalDimensions
        finder.fields.add.performClick(nil)
        XCTAssertEqual(finder.fields.entries.count, 2)
        XCTAssertFalse(finder.query === first)
        let second = finder.query
        XCTAssertNotNil(second.currentEditor())
        second.stringValue = "192.0.2.17"
        expectTrue(await finder.refreshMatches())
        XCTAssertEqual(finder.matchCount, 3)
        XCTAssertEqual(finder.fields.entries.map { $0.count.stringValue }, ["1 / 3", "3"])
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 6)
        XCTAssertEqual(dimensions.rows, session.terminal.terminalDimensions.rows)
        XCTAssertEqual(dimensions.cols, session.terminal.terminalDimensions.cols)
        try await settle(workspace)
        let pixels = try bitmap(session.terminal)
        for slot in [0, 1] {
            XCTAssertGreaterThan(colorPixels(SearchColorSettings.color(settings.palette(for: slot).matchBackground), in: pixels), 20)
        }
        try capture(workspace.window, name: "multi-keyword-inline.png")
        expectTrue(await finder.find(backward: false))
        expectTrue(await finder.find(backward: false))
        XCTAssertEqual(finder.currentMatch?.index, 1)
        finder.inlineBar.expand.performClick(nil)
        try await settle()
        XCTAssertTrue(finder.query === second)
        XCTAssertNotNil(finder.query.currentEditor())
        try capture(finder.window, name: "multi-keyword-window.png")
        let oldMatch = settings.matchRGB
        finder.matchColor.color = .systemPurple
        XCTAssertTrue(finder.matchColor.sendAction(try XCTUnwrap(finder.matchColor.action), to: finder.matchColor.target))
        XCTAssertNotEqual(settings.palette(for: 1).matchBackground, oldMatch)
        XCTAssertEqual(settings.matchRGB, oldMatch)
        XCTAssertEqual(SearchColorSettings(defaults: defaults).palette(for: 1), settings.palette(for: 1))
        XCTAssertTrue(finder.window!.makeFirstResponder(first))
        XCTAssertTrue(finder.query === first)
        XCTAssertEqual(finder.currentMatch?.index, 0)
        expectTrue(await finder.find(backward: false))
        XCTAssertEqual(finder.currentMatch?.index, 1)
        session.terminal.feed(text: "异常 192.0.2.17\r\n")
        expectTrue(await finder.refreshMatches())
        XCTAssertEqual(finder.fields.entries.map { $0.count.stringValue }, ["2 / 4", "2 / 4"])
        finder.present(prefill: nil, presentation: .inline)
        finder.fields.entries[0].remove.performClick(nil)
        XCTAssertTrue(finder.query === second)
        XCTAssertEqual(finder.currentMatch?.index, 1)
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 4)
        finder.dismiss()
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 0)
    }

    func testKeywordErrorsScopeAndRemovalDoNotEraseOtherFieldsOrPersistentRules() async throws {
        let workspace = try makeWorkspace()
        let a = add("A", to: workspace, text: "异常 ip ready\r\n"), b = add("B", to: workspace, text: "异常 ip ip\r\n")
        // Let the workbench finish installing its initial configuration before the test rule.
        try await settle(workspace)
        let rule = TerminalHighlightRule(id: UUID(), pattern: "ready", options: SearchOptions(), foreground: 0xAA2233, background: nil)
        await a.terminal.refreshPersistentHighlights([rule])
        XCTAssertEqual(a.terminal.persistentHighlightSummary[rule.id], 1)
        workspace.select(a.id)
        let finder = TerminalSearchController(workspace: workspace)
        defer { finder.shutdown() }
        finder.present(prefill: "异常", presentation: .detached)
        finder.scope.selectItem(at: 1); finder.regex.state = .on
        expectTrue(await finder.refreshMatches())
        finder.fields.add.performClick(nil)
        let second = finder.query
        for term in ["[", String(repeating: "a", count: 513), ""] {
            second.stringValue = term
            expectFalse(await finder.refreshMatches())
            XCTAssertEqual(finder.fields.entries[1].hasError, !term.isEmpty)
            XCTAssertEqual(a.terminal.searchHighlightSummary.total, 1)
            XCTAssertEqual(b.terminal.searchHighlightSummary.total, 1)
        }
        second.stringValue = "ip"
        expectTrue(await finder.find(backward: false))
        expectTrue(await finder.find(backward: false))
        XCTAssertEqual(workspace.selected?.id, b.id)
        XCTAssertEqual(finder.currentMatch?.id, b.id)
        XCTAssertEqual(a.terminal.searchHighlightSummary.total, 2)
        XCTAssertEqual(b.terminal.searchHighlightSummary.total, 3)
        finder.scope.selectItem(at: 0)
        expectTrue(await finder.refreshMatches())
        XCTAssertEqual(a.terminal.searchHighlightSummary.total, 0)
        XCTAssertEqual(b.terminal.searchHighlightSummary.total, 3)
        finder.fields.entries[1].remove.performClick(nil)
        XCTAssertEqual(b.terminal.searchHighlightSummary.total, 1)
        finder.dismiss()
        XCTAssertEqual(a.terminal.persistentHighlightSummary[rule.id], 1)
        XCTAssertEqual(b.terminal.searchHighlightSummary.total, 0)
    }

    func testSplitNestedMergeKeepsIdleIndicatorsForEachPane() async throws {
        let workspace = try makeWorkspace()
        try setLayoutCanvas(workspace)
        let a = add("开发服务器", to: workspace, text: "OFFLINE DEMO · 开发环境\r\n$ pwd\r\n/home/dev\r\n"),
            b = add("日志监控", to: workspace, text: "OFFLINE DEMO · 日志监控\r\n[INFO] service ready\r\n"),
            c = add("数据库", to: workspace, text: "OFFLINE DEMO · 数据库\r\n$ uptime\r\n14 days\r\n")
        try await settle(workspace)
        let original = workspace.layout.activePane
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: original, edge: .right))
        try await settle(workspace)
        XCTAssertEqual(workspace.layout.panes.count, 2)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(c.id, from: workspace, to: workspace, pane: original, edge: .bottom))
        try await settle(workspace)
        XCTAssertEqual(workspace.layout.panes.count, 3)
        XCTAssertEqual(workspace.sessions.map(\.id), [a.id, c.id, b.id])
        for pane in workspace.panes.values {
            XCTAssertGreaterThanOrEqual(pane.view.bounds.width, CGFloat(WorkspaceSplitSizing.minimumWidth))
            XCTAssertGreaterThanOrEqual(pane.view.bounds.height, CGFloat(WorkspaceSplitSizing.minimumHeight))
            let button = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == pane.state?.selected })
            XCTAssertTrue(button.attributedTitle.string.hasPrefix("○ "))
            XCTAssertEqual(button.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .secondaryLabelColor)
            XCTAssertNotNil(pane.selected?.terminal.window)
        }
        try capture(workspace.window, name: "nested-splits.png")
        XCTAssertTrue(SessionMoveCoordinator.shared.move(c.id, from: workspace, to: workspace, pane: original))
        try await settle(workspace)
        XCTAssertEqual(workspace.layout.panes.count, 2)
        XCTAssertTrue(workspace.session(a.id) === a); XCTAssertTrue(workspace.session(b.id) === b); XCTAssertTrue(workspace.session(c.id) === c)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: original))
        XCTAssertEqual(workspace.layout.panes.count, 1)
    }
    func testNativeDividerCanResizeAndRetainsRatioAcrossTabMoves() async throws {
        let workspace = try makeWorkspace()
        try setLayoutCanvas(workspace)
        let a = add("A", to: workspace), b = add("B", to: workspace), c = add("C", to: workspace)
        try await settle(workspace)
        let firstPane = workspace.layout.activePane
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: firstPane, edge: .right))
        try await settle(workspace)
        let split = try XCTUnwrap(descendants(workspace.layoutContainer).compactMap { $0 as? NSSplitView }.first)
        XCTAssertEqual(descendants(workspace.layoutContainer).compactMap { $0 as? SplitDividerHandle }.count, 1)
        let dividerPoint = split.convert(NSPoint(x: split.arrangedSubviews[0].frame.maxX + 0.5, y: 100), to: split.superview)
        XCTAssertTrue(split.hitTest(dividerPoint) is SplitDividerHandle)
        split.setPosition(790, ofDividerAt: 0); try await settle(workspace)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, 790, accuracy: 2)
        let width = split.arrangedSubviews[0].frame.width
        XCTAssertTrue(SessionMoveCoordinator.shared.move(c.id, from: workspace, to: workspace, pane: firstPane, index: 0))
        try await settle(workspace)
        XCTAssertEqual(workspace.panes[firstPane]!.view.frame.width, width, accuracy: 2)
        workspace.window?.setContentSize(NSSize(width: 1000, height: 800)); try await settle(workspace)
        XCTAssertGreaterThanOrEqual(workspace.panes[firstPane]!.view.bounds.width, CGFloat(WorkspaceSplitSizing.minimumWidth))
        XCTAssertTrue(workspace.session(a.id) === a)
    }
    func testSmallCanvasRejectsNestedSplitAndClampsDividerWithoutLosingSessions() async throws {
        let workspace = try makeWorkspace()
        try setLayoutCanvas(workspace, width: 1000, height: 500)
        let a = add("A", to: workspace), b = add("B", to: workspace), c = add("C", to: workspace)
        try await settle(workspace)
        let pane = workspace.layout.activePane
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: pane, edge: .right))
        workspace.window?.setContentSize(NSSize(width: 1000, height: (workspace.window?.contentMinSize.height ?? 0) + 20))
        try await settle(workspace)
        let before = workspace.layout
        XCTAssertFalse(SessionMoveCoordinator.shared.move(c.id, from: workspace, to: workspace, pane: pane, edge: .bottom))
        XCTAssertEqual(workspace.layout, before)
        let split = try XCTUnwrap(descendants(workspace.layoutContainer).compactMap { $0 as? NSSplitView }.first)
        let available = split.bounds.width - split.dividerThickness
        split.setPosition(available, ofDividerAt: 0); try await settle(workspace)
        XCTAssertLessThan(split.arrangedSubviews[0].frame.width, available)
        for pane in workspace.panes.values {
            XCTAssertGreaterThanOrEqual(pane.view.frame.width, try XCTUnwrap(workspace.paneMinimums[pane.id]).width)
        }
        XCTAssertTrue(workspace.session(a.id) === a)
        XCTAssertTrue(workspace.session(b.id) === b)
        XCTAssertTrue(workspace.session(c.id) === c)
    }
    func testTransferAcrossWindowsRetainsObjectHistoryAndCallbacks() async throws {
        let source = try makeWorkspace(), target = try makeWorkspace()
        let session = add("移动会话", to: source, text: "retained output\r\n")
        let inputGeneration = session.inputGeneration
        let terminal = session.terminal
        _ = add("另一会话", to: target)
        try await settle()
        let bytes = terminal.getBufferAsData()
        XCTAssertTrue(SessionMoveCoordinator.shared.move(session.id, from: source, to: target, pane: target.layout.activePane))
        XCTAssertTrue(source.sessions.isEmpty); XCTAssertFalse(source.window!.isVisible)
        XCTAssertTrue(target.selected === session); XCTAssertTrue(target.selected?.terminal === terminal)
        XCTAssertTrue(session.ownerWindow === target.window); XCTAssertEqual(session.inputGeneration, inputGeneration)
        XCTAssertEqual(terminal.getBufferAsData(), bytes)
        target.selectRelative(1); session.terminal.onFind?(.present(.detached))
        XCTAssertEqual(target.selected?.id, session.id)
        target.window?.close() // Also closes the finder created through the rebound callback.
    }
    func testInvalidDropsCancellationAndMinimumSizeAreTransactional() async throws {
        let workspace = try makeWorkspace()
        try setLayoutCanvas(workspace, width: 1000, height: 500)
        let a = add("A", to: workspace), b = add("B", to: workspace)
        try await settle(workspace)
        let before = workspace.layout
        XCTAssertFalse(SessionMoveCoordinator.shared.finishDrag(a.id, from: workspace, at: NSPoint(x: -100, y: -100), cancelled: true))
        XCTAssertFalse(SessionMoveCoordinator.shared.move(a.id, from: workspace, to: workspace, pane: UUID()))
        XCTAssertEqual(workspace.layout, before)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: before.activePane, edge: .right))
        if let window = workspace.window { window.setContentSize(window.contentMinSize) }
        try await settle(workspace)
        let left = workspace.layout.containing(a.id)!.id, right = workspace.layout.containing(b.id)!.id
        XCTAssertFalse(SessionMoveCoordinator.shared.canDrop(a.id, from: workspace, to: workspace, pane: right, edge: .right))
        XCTAssertFalse(SessionMoveCoordinator.shared.canDrop(a.id, from: workspace, to: workspace, pane: left, edge: .top))
    }
    func testAllPaneSearchFollowsMoveAndCurrentScopeUsesFocusedPane() async throws {
        let workspace = try makeWorkspace(), other = try makeWorkspace()
        let a = add("A", to: workspace, text: "match match\r\n"), b = add("B", to: workspace, text: "match\r\n")
        try await settle(workspace)
        let pane = workspace.layout.activePane
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: pane, edge: .right))
        try await settle(workspace)
        let finder = TerminalSearchController(workspace: workspace)
        defer { finder.window?.close() }
        finder.query.stringValue = "match"; finder.scope.selectItem(at: 1); await finder.refreshMatches()
        XCTAssertEqual(finder.matchCount, 3)
        finder.scope.selectItem(at: 0); workspace.activatePane(pane); await finder.refreshMatches()
        XCTAssertEqual(finder.matchCount, 2)
        XCTAssertEqual(a.terminal.searchHighlightSummary.total, 2); XCTAssertEqual(b.terminal.searchHighlightSummary.total, 0)
        finder.scope.selectItem(at: 1); await finder.refreshMatches()
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: other, pane: other.layout.activePane))
        await finder.refreshMatches()
        XCTAssertEqual(finder.matchCount, 2); XCTAssertEqual(b.terminal.searchHighlightSummary.total, 0)
    }
    func testLiveFinderKeepsNavigationWhileIdleAndRefreshesNewOutput() async throws {
        let workspace = try makeWorkspace(), session = add("Live", to: workspace, text: "target target\r\n")
        try await settle(workspace)
        workspace.showSearch()
        let finder = try XCTUnwrap(workspace.searchController)
        finder.query.stringValue = "target"; await finder.refreshMatches()
        expectTrue(await finder.find(backward: false))
        try await settle(workspace)
        XCTAssertEqual(finder.currentMatch?.index, 0)
        try await settle(workspace)
        XCTAssertEqual(finder.currentMatch?.index, 0)
        session.terminal.feed(text: "target\r\n")
        try await settle(workspace)
        XCTAssertEqual(finder.matchCount, 3)
        // New output must preserve an existing match, not restore the old
        // revision-based cursor reset that caused navigation to jump.
        XCTAssertEqual(finder.currentMatch?.id, session.id)
        XCTAssertEqual(finder.currentMatch?.index, 0)
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 3)
        expectTrue(await finder.find(backward: false))
        XCTAssertEqual(finder.currentMatch?.index, 1)
        expectTrue(await finder.find(backward: true))
        XCTAssertEqual(finder.currentMatch?.index, 0)
        // Changing the query is different from appending output: it resets navigation.
        finder.query.stringValue = "tar"; expectTrue(await finder.refreshMatches())
        XCTAssertEqual(finder.matchCount, 3)
        XCTAssertNil(finder.currentMatch)
    }
    func testDetachOutsideWindowsRetainsSessionAndClosesEmptySource() async throws {
        let source = try makeWorkspace(), session = add("Detach", to: source, text: "keep me\r\n")
        try await settle(source)
        var created: SessionWindowController?
        source.onCreateDetachedWindow = {
            let next = try? self.makeWorkspace(); created = next; return next
        }
        XCTAssertTrue(SessionMoveCoordinator.shared.finishDrag(session.id, from: source,
            at: NSPoint(x: -100_000, y: -100_000), cancelled: false))
        let target = try XCTUnwrap(created)
        XCTAssertFalse(source.window!.isVisible); XCTAssertTrue(target.selected === session)
        XCTAssertTrue(session.ownerWindow === target.window)
        XCTAssertTrue(target.window!.isVisible)
        XCTAssertTrue(NSScreen.screens.contains { $0.visibleFrame.intersects(target.window!.frame) })
    }

}
