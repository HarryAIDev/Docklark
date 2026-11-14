import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class ToolCenterStateTests: XCTestCase {
    private final class Vault: PasswordVault {
        func password(account: String) async throws -> String? { nil }
        func save(_ password: String, account: String) async throws {}
        func remove(account: String) async throws {}
    }
    private func workspace() throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-action-tests-" + UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: Vault())
        let workspace = SessionWindowController(store: store, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        addTeardownBlock { @MainActor in workspace.close(); try? FileManager.default.removeItem(at: directory) }
        return workspace
    }
    private func connected(_ workspace: SessionWindowController) async throws -> TerminalFixture {
        let fixture = try TerminalFixture()
        addTeardownBlock { await fixture.cleanup() }
        try await fixture.local()
        let port = try fixture.startServer(forceCommand: false, sftp: true)
        try await Task.sleep(for: .milliseconds(200))
        fixture.type(fixture.connectCommand(port: port))
        try await fixture.wait { fixture.session.state == .connected && fixture.session.resourceMonitorTarget != nil }
        var layout = workspace.layout; layout.insert(fixture.session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(fixture.session))
        return fixture
    }
    private func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    private func table(_ tools: ToolCenterController) throws -> NSTableView {
        try XCTUnwrap(views(try XCTUnwrap(tools.window?.contentView)).compactMap { $0 as? NSTableView }.first)
    }
    private func button(_ id: String, _ tools: ToolCenterController) throws -> NSButton {
        try XCTUnwrap(views(try XCTUnwrap(tools.window?.contentView)).compactMap { $0 as? NSButton }
            .first { $0.identifier?.rawValue == "Docklark.Tools.Action." + id })
    }
    private func controls(_ tools: ToolCenterController) throws -> [NSView] { views(try XCTUnwrap(tools.window?.contentView)) }
    private func show(_ workspace: SessionWindowController, page: ToolCenterPage) -> ToolCenterController {
        let tools = ToolCenterController(store: workspace.store); tools.preferredWorkspace = workspace; tools.show(page)
        addTeardownBlock { @MainActor in tools.close() }; return tools
    }
    private func containerData(_ entries: [(String, String)]) throws -> Data {
        try JSONSerialization.data(withJSONObject: entries.map { id, name in
            ["Id": id, "Name": "/" + name, "Config": ["Image": "test-image"],
             "State": ["Status": "exited", "Running": false], "NetworkSettings": ["Ports": [:]]] as [String: Any]
        })
    }
    private func capture(_ tools: ToolCenterController, name: String) throws {
        guard let directory = UITestEvidence.directory, let root = tools.window?.contentView else { return }
        root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    func testSortingFilteringAndRemovalNeverChangeTheSelectedObject() throws {
        let workspace = try workspace()
        for name in ["C", "B", "A"] { workspace.open(ConnectionProfile(name: name, host: "example.invalid", username: "demo"), startImmediately: false) }
        let tools = show(workspace, page: .sessions), table = try table(tools)
        let original = try XCTUnwrap(workspace.sessions.first { $0.displayName == "C" })
        let originalRow = try XCTUnwrap(workspace.sessions.firstIndex { $0.id == original.id })
        table.selectRowIndexes(IndexSet(integer: originalRow), byExtendingSelection: false)
        table.sortDescriptors = [NSSortDescriptor(key: "0", ascending: true)]
        XCTAssertEqual(tools.selectedKey, original.id.uuidString)
        let search = try XCTUnwrap(controls(tools).compactMap { $0 as? NSSearchField }.first)
        search.stringValue = "B"; tools.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertNil(tools.selectedKey); XCTAssertFalse(try button("close", tools).isEnabled)
        search.stringValue = ""; tools.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertNil(tools.selectedKey)
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let removed = try XCTUnwrap(tools.selectedKey.flatMap(UUID.init(uuidString:)))
        workspace.closeTab(removed); tools.tick()
        XCTAssertNil(tools.selectedKey); XCTAssertFalse(try button("close", tools).isEnabled)
    }

    func testEmptyConnectionEntryReappearsAfterLastSessionCloses() throws {
        let workspace = try workspace(), tools = show(workspace, page: .sessions)
        let connect = try XCTUnwrap(controls(tools).first { $0.identifier?.rawValue == "Docklark.Tools.ConnectEmpty" })
        XCTAssertFalse(connect.isHidden)
        workspace.open(ConnectionProfile(name: "one", host: "example.invalid", username: "demo"), startImmediately: false)
        tools.tick(); XCTAssertTrue(connect.isHidden)
        workspace.closeTab(try XCTUnwrap(workspace.selected?.id)); tools.tick()
        XCTAssertFalse(connect.isHidden); XCTAssertEqual(try table(tools).numberOfRows, 0)
    }

    func testOfflineForwardingKeepsSavedRuleEditingButDisablesRemoteOperations() throws {
        let workspace = try workspace()
        var profile = ConnectionProfile(name: "offline", host: "example.invalid", username: "demo")
        var options = ConnectionOptions()
        options.forwards = [SSHPortForward(kind: .local, listenPort: 42424, destinationHost: "127.0.0.1", destinationPort: 80)]
        profile.sshOptions = options; XCTAssertTrue(workspace.store.upsert(profile))
        workspace.open(profile, startImmediately: false)
        let tools = show(workspace, page: .forwarding)
        XCTAssertTrue(try button("newForward", tools).isEnabled)
        XCTAssertFalse(try button("editForward", tools).isEnabled)
        try table(tools).selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(try button("editForward", tools).isEnabled)
        for id in ["start", "stop"] { XCTAssertFalse(try button(id, tools).isEnabled) }
        try capture(tools, name: "forwarding-offline")
    }

    func testContainerAsyncResultsRestoreButtonsAndRejectStaleSessionResults() async throws {
        let workspace = try workspace(), fixture = try await connected(workspace)
        var queries: [(String, (Result<Data, ResourceMonitorError>) -> Void)] = []
        let tools = ToolCenterController(store: workspace.store, queryRunner: { _, command, _, done in
            queries.append((command, done)); return {}
        })
        tools.preferredWorkspace = workspace; tools.selectSession(fixture.session); tools.show(.containers)
        defer { tools.close() }
        let ids = ["details", "start", "stop", "restart", "logs", "shell"]
        for id in ids { XCTAssertFalse(try button(id, tools).isEnabled) }
        XCTAssertEqual(queries.count, 1)
        let c = String(repeating: "c", count: 64), a = String(repeating: "a", count: 64)
        queries[0].1(.success(try containerData([(c, "C"), (a, "A")])))
        let table = try table(tools)
        XCTAssertEqual(table.numberOfRows, 2)
        for id in ids { XCTAssertFalse(try button(id, tools).isEnabled) }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        for id in ids { XCTAssertTrue(try button(id, tools).isEnabled, id) }
        XCTAssertEqual(queries.count, 2); XCTAssertEqual(queries[1].0, RemoteToolCommand.containerStats)
        queries[1].1(.failure(.commandFailed(1)))
        table.sortDescriptors = [NSSortDescriptor(key: "0", ascending: true)]
        XCTAssertEqual(tools.selectedKey, c)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            tools.window?.appearance = NSAppearance(named: appearance)
            try capture(tools, name: "containers-enabled-" + appearance.rawValue)
        }
        let refresh = try XCTUnwrap(controls(tools).compactMap { $0 as? NSButton }.first { $0.title == toolText("立即刷新", "Refresh now") })
        refresh.performClick(nil)
        XCTAssertEqual(queries.count, 3)
        queries[2].1(.success(try containerData([(a, "A")])))
        XCTAssertNil(tools.selectedKey)
        for id in ids { XCTAssertFalse(try button(id, tools).isEnabled) }
        queries[3].1(.success(Data()))
        refresh.performClick(nil)
        let late = queries.last!.1
        fixture.session.disconnect(); try await fixture.wait { fixture.session.state == .local }
        tools.tick()
        late(.success(try containerData([(c, "STALE")])))
        XCTAssertEqual(table.numberOfRows, 0)
        for id in ids { XCTAssertFalse(try button(id, tools).isEnabled) }
        let picker = try XCTUnwrap(controls(tools).compactMap { $0 as? NSPopUpButton }.first)
        XCTAssertTrue(picker.titleOfSelectedItem?.contains(toolText("所选会话不可用", "Selected session unavailable")) == true)
        XCTAssertEqual(picker.selectedItem?.representedObject as? UUID, fixture.session.id)
        fixture.session.reconnect(); try await fixture.wait { fixture.session.state == .connected }
        tools.tick()
        XCTAssertFalse(picker.titleOfSelectedItem?.contains(toolText("所选会话不可用", "Selected session unavailable")) == true)
        late(.success(try containerData([(c, "OLD GENERATION")])))
        XCTAssertEqual(table.numberOfRows, 0)
        queries.last!.1(.success(try containerData([(a, "Fresh")])))
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(try button("logs", tools).isEnabled)
    }

    func testProcessSnapshotEnablesActionsAndDisconnectClearsThem() async throws {
        let workspace = try workspace(), fixture = try await connected(workspace)
        var replies: [ResourceMonitor.Completion] = []
        let processes = ProcessSnapshotService(schedulesAutomatically: false) { _, done in replies.append(done); return {} }
        let tools = ToolCenterController(store: workspace.store, processes: processes)
        tools.preferredWorkspace = workspace; tools.selectSession(fixture.session); tools.show(.processes)
        defer { tools.close() }
        XCTAssertFalse(try button("details", tools).isEnabled)
        XCTAssertEqual(replies.count, 1)
        replies[0](.success(Data("321\t12345\tdemo\t4\t1024\tprocess\n".utf8)))
        try table(tools).selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(try button("details", tools).isEnabled); XCTAssertTrue(try button("terminate", tools).isEnabled)
        tools.tick(); XCTAssertTrue(try button("terminate", tools).isEnabled)
        fixture.session.disconnect(); try await fixture.wait { fixture.session.state == .local }
        tools.tick()
        XCTAssertFalse(try button("details", tools).isEnabled); XCTAssertFalse(try button("terminate", tools).isEnabled)
    }
    func testContainerCardsSelectTheSameIdentityAndKeepActionsBoundToIt() async throws {
        let workspace = try workspace(), fixture = try await connected(workspace)
        var replies: [(Result<Data, ResourceMonitorError>) -> Void] = []
        let tools = ToolCenterController(store: workspace.store, queryRunner: { _, _, _, done in replies.append(done); return {} })
        tools.preferredWorkspace = workspace; tools.selectSession(fixture.session); tools.show(.containers)
        defer { tools.close() }
        let id = String(repeating: "a", count: 64)
        let originalWidth = try XCTUnwrap(tools.window).frame.width
        let data = try containerData([(id, "Target container")])
        let longImage = String(repeating: "registry.example/image-with-a-long-version-tag-", count: 20)
        replies[0](.success(Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "test-image", with: longImage).utf8)))
        replies[1](.success(Data(#"{"ID":"aaaaaaaaaaaa","CPUPerc":"2.0%","MemUsage":"10MiB / 1GiB","PIDs":4}"#.utf8)))
        let toggle = try XCTUnwrap(controls(tools).compactMap { $0 as? NSButton }.first { $0.title == toolText("表格／卡片", "Table / cards") })
        toggle.performClick(nil)
        tools.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(try XCTUnwrap(tools.window).frame.width, originalWidth + 1)
        XCTAssertTrue(try table(tools).enclosingScrollView?.isHidden == true)
        let card = try XCTUnwrap(controls(tools).compactMap { $0 as? OverviewCardButton }.first)
        XCTAssertTrue(card.title.contains("Target container")); XCTAssertTrue(card.title.contains("2.0%"))
        card.performClick(nil)
        XCTAssertEqual(tools.selectedKey, id); XCTAssertTrue(try button("logs", tools).isEnabled)
        toggle.performClick(nil)
        XCTAssertFalse(try table(tools).enclosingScrollView?.isHidden ?? true)
        XCTAssertEqual(tools.selectedKey, id)
        fixture.session.disconnect(); try await fixture.wait { fixture.session.state == .local }
        tools.tick(); XCTAssertFalse(try button("logs", tools).isEnabled)
    }
    func testCurrentSessionPickerFollowsTabChangesAndDiscardsPreviousReply() async throws {
        let workspace = try workspace(), first = try await connected(workspace)
        var queries: [(RemoteMonitorTarget, (Result<Data, ResourceMonitorError>) -> Void)] = []
        let tools = ToolCenterController(store: workspace.store, queryRunner: { target, _, _, done in queries.append((target, done)); return {} })
        tools.preferredWorkspace = workspace; tools.show(.containers)
        defer { tools.close() }
        XCTAssertEqual(queries.first?.0.generation, first.session.monitoringGeneration)
        let previous = try XCTUnwrap(queries.first?.1)
        let second = try await connected(workspace)
        tools.tick()
        XCTAssertEqual(queries.last?.0.generation, second.session.monitoringGeneration)
        previous(.success(try containerData([(String(repeating: "b", count: 64), "STALE FIRST TAB")])))
        XCTAssertEqual(try table(tools).numberOfRows, 0)
        queries.last?.1(.success(try containerData([(String(repeating: "c", count: 64), "SECOND TAB")])))
        XCTAssertEqual(try table(tools).numberOfRows, 1)
        let picker = try XCTUnwrap(controls(tools).compactMap { $0 as? NSPopUpButton }.first)
        XCTAssertEqual(picker.titleOfSelectedItem, toolText("当前会话", "Current session"))
    }
}
