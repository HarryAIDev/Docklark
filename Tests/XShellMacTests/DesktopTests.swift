import AppKit
import XCTest
import SessionCore
@testable import XShellMac

/// Real AppKit layout/lifecycle tests; offline sessions NEVER start an SSH process.
@MainActor
final class DesktopTests: XCTestCase {
    private func store() throws -> CatalogStore {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let result = CatalogStore(url: path.appendingPathComponent("catalog.json"))
        XCTAssertNil(result.loadError)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        result.modify { catalog in
            catalog.connections = [
                ConnectionProfile(name: "开发服务器", kind: .direct, host: "example.invalid", username: "test", group: "开发"),
                ConnectionProfile(name: "测试堡垒机", host: "example.invalid", username: "test", group: "测试")
            ]
            catalog.commands = [QuickCommand(name: "查看目录", text: "pwd"), QuickCommand(name: "查看用户", text: "whoami"),
                                QuickCommand(name: "测试操作", text: "echo test", mode: .execute, dangerous: true)]
        }
        return result
    }
    func testWorkspaceLayoutAndStableTabs() async throws {
        _ = NSApplication.shared
        let catalog = try store(), workspace = SessionWindowController(store: catalog, recents: RecentConnectionsStore(persists: false))
        workspace.showWindow(nil)
        defer { workspace.window?.close() }
        for profile in catalog.value.connections { workspace.open(profile, startImmediately: false) }
        workspace.open(catalog.value.connections[0], startImmediately: false)
        let ids = workspace.sessions.map(\.id), views = workspace.sessions.map { ObjectIdentifier($0.terminal) }
        XCTAssertEqual(Set(ids).count, 3); XCTAssertEqual(Set(views).count, 3)
        XCTAssertFalse(workspace.hasRunningSession)
        for _ in 0..<10 { workspace.selectRelative(1) }
        XCTAssertEqual(workspace.sessions.map(\.id), ids)
        XCTAssertEqual(workspace.sessions.map { ObjectIdentifier($0.terminal) }, views)
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let selected = try XCTUnwrap(workspace.selected)
        XCTAssertGreaterThan(selected.view.bounds.width, 700)
        XCTAssertGreaterThan(selected.view.bounds.height, 300)
        XCTAssertGreaterThan(selected.terminal.terminalDimensions.rows, 10)
        selected.terminal.feed(text: "UI TEST · OFFLINE / 未连接服务器\r\n\r\nANSI: \u{1b}[32mgreen 中文\u{1b}[0m · 切换标签保留独立终端\r\n")
        try await Task.sleep(for: .milliseconds(200))
        try capture(workspace.window, name: "workspace.png")
        workspace.closeSelected()
        XCTAssertEqual(workspace.sessions.count, 2)
        XCTAssertTrue(workspace.sessions.allSatisfy { ids.contains($0.id) })
        XCTAssertEqual(catalog.value.connections.count, 2)
    }
    func testSeparateWindowsDoNotShareRuntimeSessions() async throws {
        _ = NSApplication.shared
        let catalog = try store(), first = SessionWindowController(store: catalog, recents: RecentConnectionsStore(persists: false)), second = SessionWindowController(store: catalog, recents: RecentConnectionsStore(persists: false))
        defer { first.window?.close(); second.window?.close() }
        first.open(catalog.value.connections[0], startImmediately: false)
        second.open(catalog.value.connections[0], startImmediately: false)
        let remaining = try XCTUnwrap(second.selected?.id)
        XCTAssertNotEqual(first.selected?.id, second.selected?.id)
        first.closeSelected()
        XCTAssertTrue(first.sessions.isEmpty)
        XCTAssertEqual(second.selected?.id, remaining)
        XCTAssertEqual(second.sessions.count, 1)
    }
    func testReopenAfterClosingLastWindowCreatesExactlyOneWorkspace() async throws {
        let app = NSApplication.shared
        let delegate = ApplicationDelegate(store: try store(), recents: RecentConnectionsStore(persists: false))
        let previous = Set(app.windows.map(ObjectIdentifier.init))
        func workspaces() -> [NSWindow] {
            app.windows.filter { !previous.contains(ObjectIdentifier($0)) && $0.delegate is SessionWindowController }
        }
        defer { workspaces().forEach { $0.close() } }
        _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
        let first = try XCTUnwrap(workspaces().first(where: \.isVisible))
        // Keep the closed controller alive to catch stale focus references as well.
        let closedController = first.windowController
        first.close()
        XCTAssertFalse(first.isVisible)
        withExtendedLifetime(closedController) {
            _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
        }
        let reopened = try XCTUnwrap(workspaces().first(where: \.isVisible))
        XCTAssertFalse(first === reopened)
        for _ in 0..<3 { _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: true) }
        XCTAssertEqual(workspaces().filter(\.isVisible).count, 1)
        XCTAssertTrue(reopened.isVisible)
    }
    func testReopenRestoresHiddenAndMinimizedWorkspaceWithoutReplacingSessions() async throws {
        let app = NSApplication.shared
        let catalog = try store(), delegate = ApplicationDelegate(store: catalog, recents: RecentConnectionsStore(persists: false))
        let previous = Set(app.windows.map(ObjectIdentifier.init))
        _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
        let window = try XCTUnwrap(app.windows.first {
            !previous.contains(ObjectIdentifier($0)) && $0.delegate is SessionWindowController
        })
        defer { window.close() }
        let controller = try XCTUnwrap(window.delegate as? SessionWindowController)
        controller.open(catalog.value.connections[0], startImmediately: false)
        let session = try XCTUnwrap(controller.selected)
        window.orderOut(nil)
        XCTAssertFalse(window.isVisible)
        _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
        XCTAssertTrue(window.isVisible)
        window.miniaturize(nil)
        // Dock animations complete asynchronously; allow AppKit's run loop to finish them.
        for _ in 0..<40 where !window.isMiniaturized { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(window.isMiniaturized)
        _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
        for _ in 0..<40 where window.isMiniaturized { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(window.isMiniaturized)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(controller.selected === session)
        XCTAssertEqual(controller.sessions.count, 1)
        XCTAssertFalse(controller.hasRunningSession)
    }
    func testManagersFilterAndCatalogPersists() async throws {
        _ = NSApplication.shared
        let catalog = try store(), manager = CatalogManagerController(kind: .connections, store: catalog)
        manager.showWindow(nil)
        defer { manager.window?.close() }
        let content = try XCTUnwrap(manager.window?.contentView)
        let search = try XCTUnwrap(descendants(content).compactMap { $0 as? NSSearchField }.first)
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(manager.numberOfRows(in: table), 2)
        search.stringValue = "堡垒"
        manager.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(manager.numberOfRows(in: table), 1)
        XCTAssertEqual(try catalog.file.load(), catalog.value)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        try capture(manager.window, name: "connections.png")
        let commands = CatalogManagerController(kind: .commands, store: catalog)
        commands.showWindow(nil)
        defer { commands.window?.close() }
        commands.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        try capture(commands.window, name: "commands.png")
    }
    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }
    private func capture(_ window: NSWindow?, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let content = window?.contentView else { return }
        let target = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: target.appendingPathComponent(name))
    }
}
