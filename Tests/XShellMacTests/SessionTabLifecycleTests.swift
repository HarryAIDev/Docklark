import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class SessionTabLifecycleTests: XCTestCase {
    private func fixture() throws -> TerminalFixture {
        let fixture = try TerminalFixture()
        addTeardownBlock { await fixture.cleanup() }
        return fixture
    }
    private func workspace(in directory: URL, allowsConnections: Bool = false) throws -> SessionWindowController {
        let suite = "Docklark.SessionTabTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = WorkspaceViewPreferences(defaults: defaults)
        preferences.setVisible(.monitor, false)
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent(suite + ".json")),
            allowsConnections: allowsConnections, recents: RecentConnectionsStore(persists: false), showsStartPage: false,
            colors: TerminalColorSettings(defaults: defaults), opacity: WindowOpacitySettings(defaults: defaults), viewPreferences: preferences)
        workspace.showWindow(nil)
        addTeardownBlock { @MainActor in
            workspace.sessions.forEach { $0.close() }
            for _ in 0..<150 where workspace.hasRunningSession { try? await Task.sleep(for: .milliseconds(20)) }
            workspace.window?.close(); defaults.removePersistentDomain(forName: suite)
        }
        return workspace
    }
    private func attach(_ session: SSHSession, to workspace: SessionWindowController) {
        var layout = workspace.layout; layout.insert(session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(session))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func button(_ id: UUID, in workspace: SessionWindowController) throws -> SessionTabButton {
        let pane = try XCTUnwrap(workspace.layout.containing(id))
        return try XCTUnwrap(workspace.panes[pane.id]?.tabButtons.first { $0.sessionID == id })
    }
    private func assertStatus(_ id: UUID, in workspace: SessionWindowController, symbol: String, color: NSColor,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let title = try button(id, in: workspace).attributedTitle
        XCTAssertTrue(title.string.hasPrefix(symbol + " "), title.string, file: file, line: line)
        XCTAssertEqual(title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, color, file: file, line: line)
    }
    private func captureTabs(in workspace: SessionWindowController, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"],
              let pane = workspace.panes[workspace.layout.activePane] else { return }
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        let view = pane.tabBar
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
    }

    func testNamesCommitAfterLoginAndSurviveExitFailureLocalTitlesAndReconnect() async throws {
        let f = try fixture(); f.session.start()
        try await f.wait { f.session.state == .local && f.output.contains("DOCKLARK_READY>") }
        XCTAssertEqual(f.session.displayName, "原收藏")
        f.session.displayName = "旧目标别名"
        var connectingNames: [String] = []
        f.session.onChanged = { [weak session = f.session] in
            if let session, session.state == .connecting { connectingNames.append(session.displayName) }
        }
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        XCTAssertFalse(connectingNames.isEmpty); XCTAssertTrue(connectingNames.allSatisfy { $0 == "旧目标别名" })
        let firstName = f.session.endpointLabel
        XCTAssertEqual(f.session.displayName, firstName)
        f.type("printf '\\033]0;远端标题\\007'\r")
        try await f.wait { f.session.terminalTitle == "远端标题" }
        f.type("exit\r"); try await f.wait { f.session.state == .local }
        XCTAssertEqual(f.session.displayName, firstName)
        XCTAssertEqual(f.session.tabTitle(showTerminalTitle: true), "远端标题")
        f.type("printf '\\033]0;本地标题\\007'; printf OK > local-title-processed\r")
        try await f.wait { FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("local-title-processed").path) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(f.session.tabTitle(showTerminalTitle: true), "远端标题")

        f.session.displayName = "已连接目标别名"; connectingNames.removeAll()
        f.type(f.connectCommand(port: 1))
        try await f.wait { !connectingNames.isEmpty && f.session.state == .local }
        XCTAssertTrue(connectingNames.allSatisfy { $0 == "已连接目标别名" })
        XCTAssertEqual(f.session.displayName, "已连接目标别名")
        XCTAssertEqual(f.session.terminalTitle, "远端标题")
        XCTAssertEqual(f.session.reconnectTargetLabel, "\(NSUserName()) @ 127.0.0.1 : 1")

        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        XCTAssertEqual(f.session.displayName, "已连接目标别名")
        f.session.disconnect(); try await f.wait { f.session.state == .local }
        XCTAssertEqual(f.session.displayName, "已连接目标别名")
        f.session.reconnect(); try await f.wait { f.session.state == .connected }
        XCTAssertEqual(f.session.displayName, "已连接目标别名")
        f.session.disconnect(); try await f.wait { f.session.state == .local }

        let other = try fixture(), otherPort = try other.startServer()
        try await Task.sleep(for: .milliseconds(200)); connectingNames.removeAll()
        f.type(other.connectCommand(port: otherPort)); try await f.wait { f.session.state == .connected }
        XCTAssertTrue(connectingNames.allSatisfy { $0 == "已连接目标别名" })
        XCTAssertEqual(f.session.displayName, "\(NSUserName()) @ 127.0.0.1 : \(otherPort)")
        XCTAssertTrue(f.session.terminalTitle.isEmpty)
        XCTAssertEqual(f.session.resourceMonitorTarget?.port, otherPort)
        XCTAssertEqual(f.session.sftpEndpoint?.port, otherPort)
    }

    func testReusingLocalTabPreservesTerminalAndUpdatesRetryProfileAndAppearance() async throws {
        let f = try fixture(); try await f.local()
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        let workspace = try workspace(in: f.directory, allowsConnections: true)
        attach(f.session, to: workspace)
        let id = f.session.id, terminal = f.session.terminal
        let profile = ConnectionProfile(name: "新收藏", host: "127.0.0.1", port: 1, username: NSUserName(),
                                        terminalColorScheme: .light, tabColorRGB: 0x81C784)
        XCTAssertFalse(try f.session.connect(to: profile))
        f.session.disconnect(); try await f.wait { f.session.state == .local }
        f.session.displayName = "保留旧名称"
        workspace.setTabColor(0x64B5F6, for: id); workspace.toggleTabLock(id)
        f.type("printf 'RETAINED_SCROLLBACK\\n'; printf OK > before-reuse\r")
        try await f.wait {
            FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("before-reuse").path) &&
            f.output.contains("RETAINED_SCROLLBACK")
        }
        var invalid = profile; invalid.port = 0
        let oldProfile = f.session.profile, oldGeneration = f.session.inputGeneration
        XCTAssertThrowsError(try f.session.connect(to: invalid))
        XCTAssertEqual(f.session.profile, oldProfile); XCTAssertEqual(f.session.inputGeneration, oldGeneration)
        XCTAssertNotNil(f.session.lastManualInvocation)
        workspace.open(profile)
        XCTAssertEqual(workspace.layout.tabs, [id]); XCTAssertTrue(workspace.selected === f.session)
        XCTAssertTrue(f.session.terminal === terminal); XCTAssertEqual(f.session.displayName, "保留旧名称")
        XCTAssertTrue(f.session.isLocked); XCTAssertEqual(f.session.tabAppearance.colorOverride, 0x64B5F6)
        XCTAssertEqual(f.session.tabAppearance.connectionColor, 0x81C784)
        XCTAssertEqual(f.session.terminal.colorSchemeOverride, .light)
        XCTAssertEqual(f.session.profile, profile); XCTAssertEqual(f.session.configuration, try profile.configuration())
        XCTAssertNil(f.session.lastManualInvocation); XCTAssertNotEqual(f.session.inputGeneration, oldGeneration)
        XCTAssertEqual(f.session.reconnectTargetLabel, "新收藏 · \(try profile.configuration().endpointLabel)")
        try await f.wait { f.session.state == .local }
        XCTAssertTrue(f.output.contains("RETAINED_SCROLLBACK")); XCTAssertEqual(f.session.displayName, "保留旧名称")
        XCTAssertNil(f.session.sftpEndpoint); XCTAssertNil(f.session.resourceMonitorTarget)
        let copy = try f.session.makeDuplicate()
        XCTAssertEqual(copy.profile, profile); XCTAssertNil(copy.lastManualInvocation)
        XCTAssertEqual(copy.displayName, "保留旧名称")
        f.session.reconnect(); try await f.wait { f.session.state == .local }
        XCTAssertEqual(f.session.configuration.port, 1); XCTAssertEqual(f.session.displayName, "保留旧名称")
        workspace.open(profile, startImmediately: false, at: 0)
        XCTAssertEqual(workspace.layout.tabs.count, 2); XCTAssertNotEqual(workspace.selectedTabID, id)
        workspace.addHomeTab(); workspace.open(profile, startImmediately: false)
        XCTAssertEqual(workspace.layout.tabs.count, 3); XCTAssertNotEqual(workspace.selectedTabID, id)
    }

    func testIndicatorsRefreshWithoutSelectionAcrossPanesAndInactiveWindows() async throws {
        let f = try fixture(); try await f.local()
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        let one = try workspace(in: f.directory), two = try workspace(in: f.directory)
        attach(f.session, to: one)
        let copy = try f.session.makeDuplicate(); attach(copy, to: one)
        copy.start(); try await f.wait { copy.state == .connected }
        XCTAssertEqual(one.selectedTabID, copy.id)
        try assertStatus(f.session.id, in: one, symbol: "●", color: .systemGreen)
        try assertStatus(copy.id, in: one, symbol: "●", color: .systemGreen)
        XCTAssertFalse(try button(f.session.id, in: one).selected)
        f.session.disconnect()
        try assertStatus(f.session.id, in: one, symbol: "◐", color: .systemOrange)
        try await f.wait { f.session.state == .local }
        XCTAssertEqual(one.selectedTabID, copy.id)
        try assertStatus(f.session.id, in: one, symbol: "●", color: .systemRed)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            one.window?.appearance = NSAppearance(named: appearance)
            try assertStatus(f.session.id, in: one, symbol: "●", color: .systemRed)
            try captureTabs(in: one, name: "tab-status-\(appearance == .aqua ? "light" : "dark")")
        }
        one.window?.contentView?.layoutSubtreeIfNeeded()
        one.splitTab(f.session.id, edge: .right)
        XCTAssertEqual(one.panes.count, 2)
        one.select(copy.id); f.session.reconnect()
        try assertStatus(f.session.id, in: one, symbol: "◐", color: .systemOrange)
        try await f.wait { f.session.state == .connected }
        XCTAssertEqual(one.selectedTabID, copy.id)
        try assertStatus(f.session.id, in: one, symbol: "●", color: .systemGreen)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(f.session.id, from: one, to: two, pane: two.layout.activePane))
        one.window?.makeKeyAndOrderFront(nil)
        XCTAssertFalse(try XCTUnwrap(two.window).isKeyWindow)
        f.session.disconnect(); try await f.wait { f.session.state == .local }
        XCTAssertNil(one.session(f.session.id)); XCTAssertTrue(two.session(f.session.id) === f.session)
        try assertStatus(f.session.id, in: two, symbol: "●", color: .systemRed)
        try assertStatus(copy.id, in: one, symbol: "●", color: .systemGreen)
        two.viewPreferences.setShown(.status, false)
        XCTAssertFalse(try button(f.session.id, in: two).attributedTitle.string.hasPrefix("●"))
        two.viewPreferences.setShown(.status, true)
        try assertStatus(f.session.id, in: two, symbol: "●", color: .systemRed)
    }
}
