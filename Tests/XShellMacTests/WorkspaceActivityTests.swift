import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class WorkspaceActivityTests: XCTestCase {
    private func fixture() throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "Docklark.Activity." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            showsStartPage: false, colors: TerminalColorSettings(defaults: defaults), opacity: WindowOpacitySettings(defaults: defaults),
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        workspace.activityWindowIsForeground = { _ in false }
        workspace.showWindow(nil)
        addTeardownBlock { @MainActor in
            workspace.window?.close(); defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return workspace
    }
    private func open(_ workspace: SessionWindowController, name: String) throws -> SSHSession {
        workspace.open(ConnectionProfile(name: name, host: "host.example.invalid", username: "offline"), startImmediately: false)
        return try XCTUnwrap(workspace.selected)
    }
    private func settle(_ workspace: SessionWindowController) async throws {
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func emit(_ session: SSHSession) { session.activity.recordOutput(generation: session.inputGeneration) }
    private func item(_ id: UUID, in menu: NSMenu) throws -> NSMenuItem {
        try XCTUnwrap(menu.items.first { $0.representedObject as? UUID == id })
    }
    private func select(_ item: NSMenuItem) throws {
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
    private func capture(_ workspace: SessionWindowController, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let window = workspace.window else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        window.contentView?.displayIfNeeded()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory + "/" + name + ".png"]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }

    func testUnreadTracksHiddenTabsAndBackgroundWindowsWithoutRebuildingOrResizingTabs() async throws {
        let workspace = try fixture(), a = try open(workspace, name: "后台日志"), b = try open(workspace, name: "当前会话")
        workspace.activityWindowIsForeground = { _ in true }; try await settle(workspace)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        let badge = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == a.id })
        let width = badge.bounds.width
        emit(a); XCTAssertTrue(a.activity.state.hasUnreadOutput); XCTAssertTrue(badge.hasUnreadOutput)
        XCTAssertEqual(workspace.unreadCount, 1); XCTAssertTrue(workspace.window!.title.contains(L10n.plural("activity.window_updates", count: 1)))
        for _ in 0..<1000 { emit(a) }
        XCTAssertTrue(pane.tabButtons.first { $0.sessionID == a.id } === badge)
        XCTAssertEqual(badge.bounds.width, width); XCTAssertTrue(badge.toolTip!.contains(L10n.text("activity.unread")))
        emit(b); XCTAssertFalse(b.activity.state.hasUnreadOutput)
        workspace.activityWindowIsForeground = { _ in false }; emit(b)
        XCTAssertEqual(workspace.unreadCount, 2)
        workspace.markVisibleSessionsRead(); XCTAssertEqual(workspace.unreadCount, 2)
        workspace.activityWindowIsForeground = { _ in true }
        workspace.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: workspace.window))
        XCTAssertTrue(a.activity.state.hasUnreadOutput); XCTAssertFalse(b.activity.state.hasUnreadOutput)
        workspace.select(a.id); try await settle(workspace)
        XCTAssertFalse(a.activity.state.hasUnreadOutput); XCTAssertEqual(workspace.unreadCount, 0)
        XCTAssertEqual(workspace.window?.title, a.displayName + " · Docklark")
    }

    func testVisibleSplitPanesAreReadAndActivityFollowsMoveButNotDuplicate() async throws {
        let source = try fixture(), target = try fixture()
        let a = try open(source, name: "分屏一"), b = try open(source, name: "分屏二")
        source.activityWindowIsForeground = { _ in true }
        source.splitTab(a.id, edge: .right); try await settle(source)
        XCTAssertTrue(source.isViewing(a.id)); XCTAssertTrue(source.isViewing(b.id))
        emit(a); emit(b); XCTAssertEqual(source.unreadCount, 0)
        source.activityWindowIsForeground = { _ in false }; emit(a); emit(b)
        XCTAssertEqual(source.unreadCount, 2)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(a.id, from: source, to: target, pane: target.layout.activePane))
        try await settle(target)
        XCTAssertTrue(target.session(a.id) === a); XCTAssertTrue(a.activity.state.hasUnreadOutput)
        XCTAssertEqual(source.unreadCount, 1); XCTAssertEqual(target.unreadCount, 1)
        let duplicateID = try XCTUnwrap(target.duplicateTab(a.id))
        let duplicate = try XCTUnwrap(target.session(duplicateID))
        XCTAssertFalse(duplicate.activity.state.hasUnreadOutput); XCTAssertTrue(a.activity.state.hasUnreadOutput)
        target.select(a.id); target.activityWindowIsForeground = { _ in true }; target.markVisibleSessionsRead()
        XCTAssertFalse(a.activity.state.hasUnreadOutput); XCTAssertTrue(b.activity.state.hasUnreadOutput)
        source.closeTab(b.id, confirmRunning: false); XCTAssertEqual(source.unreadCount, 0)
    }

    func testArrowScrollingMenusAndSelectionRevealPreserveSessionIdentity() async throws {
        let workspace = try fixture()
        var sessions: [SSHSession] = []
        for index in 0..<18 { sessions.append(try open(workspace, name: "服务器 \(index)")) }
        workspace.window?.setContentSize(NSSize(width: 850, height: 650))
        workspace.select(sessions[0].id); try await settle(workspace)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        XCTAssertFalse(pane.scrollLeftButton.isEnabled); XCTAssertTrue(pane.scrollRightButton.isEnabled)
        let selected = workspace.selectedTabID, x = pane.tabBar.contentView.bounds.minX
        pane.scrollRightButton.performClick(nil)
        XCTAssertGreaterThan(pane.tabBar.contentView.bounds.minX, x); XCTAssertEqual(workspace.selectedTabID, selected)
        pane.tabBar.scrollHorizontally(by: 100000)
        XCTAssertFalse(pane.scrollRightButton.isEnabled); XCTAssertTrue(pane.scrollLeftButton.isEnabled)
        pane.scrollLeftButton.performClick(nil); XCTAssertEqual(workspace.selectedTabID, selected)
        emit(sessions[4])
        let menu = WorkspaceSessionMenu.make(workspace: workspace, scope: .pane(pane.id))
        XCTAssertNotNil(try item(sessions[4].id, in: menu).image)
        XCTAssertEqual(try item(sessions[4].id, in: menu).preferredImageVisibility, .visible)
        XCTAssertTrue(try item(sessions[4].id, in: menu).accessibilityLabel()?.contains(L10n.text("activity.unread")) == true)
        let last = try XCTUnwrap(sessions.last)
        try select(item(last.id, in: menu)); try await settle(workspace)
        XCTAssertEqual(workspace.selectedTabID, last.id)
        let selectedButton = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == last.id })
        XCTAssertTrue(pane.tabBar.contentView.bounds.contains(selectedButton.frame))
        XCTAssertTrue(workspace.window?.firstResponder === last.terminal)
        let stale = try item(sessions[0].id, in: menu)
        workspace.closeTab(sessions[0].id, confirmRunning: false)
        let afterClose = workspace.selectedTabID
        try select(stale); XCTAssertEqual(workspace.selectedTabID, afterClose)
        workspace.splitTab(last.id, edge: .right); try await settle(workspace)
        for group in workspace.panes.values {
            let selected = try XCTUnwrap(group.tabButtons.first { $0.sessionID == group.state?.selected })
            XCTAssertTrue(group.tabBar.contentView.bounds.contains(selected.frame), "selected=\(selected.frame), viewport=\(group.tabBar.contentView.bounds)")
        }
    }

    func testWindowMenuGroupsPanesIncludesHomeAndDoesNotRetargetMovedEntries() async throws {
        let workspace = try fixture(), other = try fixture()
        let a = try open(workspace, name: "相同名称"), b = try open(workspace, name: "相同名称")
        workspace.addHomeTab(); let homeID = try XCTUnwrap(workspace.selectedTabID)
        workspace.splitTab(a.id, edge: .right); try await settle(workspace)
        let menu = WorkspaceSessionMenu.make(workspace: workspace, scope: .window)
        XCTAssertEqual(menu.items.compactMap { $0.representedObject as? UUID }.count, 3)
        XCTAssertEqual(menu.items.filter { $0.title.hasPrefix(L10n.text("activity.pane_group", "").trimmingCharacters(in: .whitespaces)) }.count, 2)
        XCTAssertTrue(try item(b.id, in: menu).title.contains(b.endpointLabel))
        try select(item(homeID, in: menu)); XCTAssertEqual(workspace.selectedTabID, homeID)
        try select(item(b.id, in: menu)); XCTAssertEqual(workspace.selectedTabID, b.id)
        let otherPane = try XCTUnwrap(workspace.panes.values.first { $0.id != workspace.layout.activePane })
        let responder = workspace.window?.firstResponder
        let windowMenu = try XCTUnwrap(otherPane.statusAccessory.menuProvider?())
        XCTAssertEqual(workspace.selectedTabID, b.id); XCTAssertTrue(workspace.window?.firstResponder === responder)
        XCTAssertEqual(try item(b.id, in: windowMenu).state, .on)
        let paneMenu = WorkspaceSessionMenu.make(workspace: workspace, scope: .pane(otherPane.id))
        XCTAssertEqual(try item(a.id, in: paneMenu).state, .on)
        XCTAssertEqual(workspace.selectedTabID, b.id)
        let stale = try item(a.id, in: menu)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(a.id, from: workspace, to: other, pane: other.layout.activePane))
        let selected = workspace.selectedTabID
        try select(stale); XCTAssertEqual(workspace.selectedTabID, selected)
        XCTAssertTrue(other.session(a.id) === a)
    }

    func testStatusGridTrafficAndFixedNavigationFitNarrowPanes() async throws {
        let workspace = try fixture(), session = try open(workspace, name: "会话状态")
        try await settle(workspace)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        let size = session.terminal.terminalDimensions
        XCTAssertTrue(pane.monitorBar.terminalInfoField.stringValue.contains("\(size.cols)×\(size.rows)"))
        pane.monitorBar.updateSessionStatus(.init(state: .connected, columns: 144, rows: 35))
        XCTAssertEqual(pane.monitorBar.terminalInfoField.stringValue, "SSH2 · xterm-256color · 144×35")
        let responder = workspace.window?.firstResponder
        session.activity.recordSent(generation: session.inputGeneration)
        session.activity.recordReceived(generation: session.inputGeneration)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(pane.statusAccessory.sendImage.toolTip, L10n.text("activity.sending"))
        XCTAssertEqual(pane.statusAccessory.receiveImage.toolTip, L10n.text("activity.receiving"))
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertEqual(pane.statusAccessory.sendImage.toolTip, L10n.text("activity.send_idle"))
        XCTAssertEqual(pane.statusAccessory.receiveImage.toolTip, L10n.text("activity.receive_idle"))
        XCTAssertTrue(workspace.window?.firstResponder === responder); XCTAssertFalse(session.activity.state.hasUnreadOutput)
        let second = try open(workspace, name: "第二分屏")
        workspace.splitTab(second.id, edge: .right)
        workspace.window?.setContentSize(NSSize(width: 600, height: 500)); try await settle(workspace)
        for pane in workspace.panes.values {
            XCTAssertLessThan(pane.view.bounds.width, 320)
            XCTAssertEqual(pane.statusAccessory.sessionsButton.title, "▾")
            XCTAssertGreaterThan(pane.monitorOverflow.bounds.width, 0)
            XCTAssertTrue(pane.view.bounds.contains(pane.statusAccessory.convert(pane.statusAccessory.bounds, to: pane.view)))
            for button in [pane.scrollLeftButton, pane.scrollRightButton, pane.tabListButton] {
                let frame = button.convert(button.bounds, to: pane.tabStrip)
                XCTAssertTrue(pane.tabStrip.bounds.contains(frame), "strip=\(pane.tabStrip.bounds), button=\(frame), navigation=\(String(describing: button.superview?.frame))")
            }
            XCTAssertEqual(pane.tabBar.bounds.height, 30, accuracy: 0.1)
        }
        workspace.addHomeTab(); try await settle(workspace)
        XCTAssertTrue(try XCTUnwrap(workspace.panes[workspace.layout.activePane]).monitorBar.terminalInfoField.isHidden)
    }

    func testActivityScreenshotsInBothThemesAndSplitLayouts() async throws {
        let workspace = try fixture()
        let a = try open(workspace, name: "后台日志服务"), b = try open(workspace, name: "当前终端")
        b.terminal.feed(text: "DOCKLARK · OFFLINE ACTIVITY PREVIEW\r\n\r\n$ tail -f application.log\r\n[INFO] server ready\r\n")
        for index in 0..<9 { _ = try open(workspace, name: "服务器 \(index + 3)") }
        workspace.select(b.id); emit(a); try await settle(workspace)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            workspace.window?.appearance = NSAppearance(named: appearance)
            let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
            pane.monitorBar.updateSessionStatus(.init(state: .connected, columns: b.terminal.terminalDimensions.cols, rows: b.terminal.terminalDimensions.rows))
            pane.statusAccessory.updateTraffic(.init(isSending: true, isReceiving: true))
            try capture(workspace, name: "tab-activity-" + name)
        }
        workspace.splitTab(a.id, edge: .right); try await settle(workspace)
        try capture(workspace, name: "tab-activity-split")
    }

    func testFooterMenuOpensAboveAndAlignsForBothCoordinateSystems() {
        let size = NSSize(width: 420, height: 360), button = NSRect(x: 0, y: 0, width: 90, height: 24)
        let normal = SessionStatusAccessoryView.menuOrigin(size: size, bounds: button, isFlipped: false)
        XCTAssertGreaterThanOrEqual(normal.y - size.height, button.maxY)
        XCTAssertEqual(normal.x + size.width, button.maxX)
        let flipped = SessionStatusAccessoryView.menuOrigin(size: size, bounds: button, isFlipped: true)
        XCTAssertLessThanOrEqual(flipped.y + size.height, button.minY)
        XCTAssertEqual(flipped.x + size.width, button.maxX)
    }
}
