import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class OperationsWorkbenchTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func fixture() async throws -> TerminalFixture {
        let f = try TerminalFixture(); addTeardownBlock { await f.cleanup() }
        try await f.local()
        let port = try f.startServer(forceCommand: false, sftp: true)
        try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        return f
    }
    private func workspace(_ f: TerminalFixture) -> SessionWindowController {
        let workspace = SessionWindowController(store: CatalogStore(url: f.directory.appendingPathComponent("catalog.json")), allowsConnections: false, showsStartPage: false)
        var layout = workspace.layout; layout.insert(f.session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(f.session))
        workspace.showWindow(nil); workspace.window?.setContentSize(NSSize(width: 1280, height: 820))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        return workspace
    }
    func testPanelPreferencesClampAndNewWindowsInheritWithoutSwitchingExistingWindow() async throws {
        _ = NSApplication.shared
        let suite = "Docklark.Operations." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = WorkspacePanelPreferences(defaults: defaults)
        XCTAssertEqual(preferences.preset, .terminal)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"))
        let first = SessionWindowController(store: store, allowsConnections: false, panelPreferences: preferences)
        defer { first.window?.close() }
        preferences.preset = .operations; preferences.inspectorWidth = 1000; preferences.filesHeight = 1
        let second = SessionWindowController(store: store, allowsConnections: false, panelPreferences: WorkspacePanelPreferences(defaults: defaults))
        defer { second.window?.close() }
        XCTAssertEqual(first.toolPanels.preset, .terminal)
        XCTAssertEqual(second.toolPanels.preset, .operations)
        XCTAssertEqual(preferences.inspectorWidth, 480); XCTAssertEqual(preferences.filesHeight, 220)
        XCTAssertTrue(first.sessions.isEmpty); XCTAssertTrue(second.sessions.isEmpty)
        first.showWindow(nil); second.showWindow(nil)
        first.toolPanels.applyPreset(.operations)
        first.window?.contentView?.layoutSubtreeIfNeeded(); second.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let firstPanel = try XCTUnwrap(descendants(first.toolPanels.view).first { $0.identifier?.rawValue == "Docklark.Resources" })
        let secondPanel = try XCTUnwrap(descendants(second.toolPanels.view).first { $0.identifier?.rawValue == "Docklark.Resources" })
        XCTAssertEqual(firstPanel.bounds.width, 280, accuracy: 1)
        XCTAssertEqual(secondPanel.bounds.width, 480, accuracy: 1)
    }
    func testOperationsGeometryStateAndNarrowWindowRecoveryWithRealSSH() async throws {
        let f = try await fixture(), workspace = workspace(f)
        defer { workspace.window?.close() }
        workspace.toolPanels.applyPreset(.operations)
        try await f.wait { workspace.toolPanels.filesVisible && workspace.toolPanels.inspectorVisible }
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let panel = try XCTUnwrap(descendants(workspace.toolPanels.view).first { $0.identifier?.rawValue == "Docklark.Resources" })
        XCTAssertGreaterThan(panel.bounds.height, workspace.toolPanels.view.bounds.height - 3)
        XCTAssertEqual(panel.bounds.width, 280, accuracy: 1)
        XCTAssertGreaterThanOrEqual(f.session.terminal.terminalDimensions.rows, 18)
        let browser = try XCTUnwrap(workspace.toolPanels.filesBrowser)
        let remote = try XCTUnwrap(descendants(workspace.toolPanels.view).compactMap { $0 as? SFTPFilePane }.first { $0.remote })
        let visibleHeight = try XCTUnwrap(remote.table.enclosingScrollView).contentSize.height
        XCTAssertGreaterThanOrEqual(visibleHeight, 6 * (remote.table.rowHeight + remote.table.intercellSpacing.height) - 1)
        let bars = descendants(panel).compactMap { $0 as? ResourceMonitorBar }
        XCTAssertEqual(bars.first?.connectionField.stringValue, f.session.monitoringEndpointLabel)
        XCTAssertEqual(bars.first?.stateField.stringValue, f.session.state.indicator)
        XCTAssertFalse(bars.first?.detailsText.contains("状态：未连接") == true)
        workspace.window?.setContentSize(NSSize(width: 780, height: 820))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(workspace.toolPanels.inspectorVisible)
        XCTAssertTrue(workspace.toolPanels.filesVisible)
        XCTAssertTrue(workspace.toolPanels.filesBrowser === browser)
        workspace.window?.setContentSize(NSSize(width: 1280, height: 820))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await f.wait { workspace.toolPanels.inspectorVisible }
        workspace.toolPanels.applyPreset(.terminal)
        XCTAssertFalse(workspace.toolPanels.filesVisible); XCTAssertFalse(workspace.toolPanels.inspectorVisible)
        XCTAssertEqual(f.session.state, .connected)
        XCTAssertFalse(browser.isEmbedded)
    }
    func testCompactFileUploadDownloadQueueAndReparentingOnRealSFTP() async throws {
        let f = try await fixture(), workspace = workspace(f)
        defer { workspace.window?.close() }
        let source = f.directory.appendingPathComponent("source"), remoteDirectory = f.directory.appendingPathComponent("remote"), downloads = f.directory.appendingPathComponent("downloads")
        for directory in [source, remoteDirectory, downloads] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        let bytes = Data((0..<131072).map { UInt8($0 % 251) }), name = "测试 file.txt"
        let file = source.appendingPathComponent(name); try bytes.write(to: file)
        workspace.toolPanels.applyPreset(.operations)
        let browser = try XCTUnwrap(workspace.toolPanels.filesBrowser)
        browser.navigateToTerminalDirectory(remoteDirectory.path)
        let remote = browser.remotePane, local = browser.localPane
        try await f.wait { URL(fileURLWithPath: remote.directory).resolvingSymlinksInPath() == remoteDirectory.resolvingSymlinksInPath() && !remote.busy }
        XCTAssertTrue(browser.isEmbedded); XCTAssertTrue(remote.isCompact); XCTAssertFalse(browser.compactLocalVisible)
        local.onNavigate?(downloads.path)
        try await f.wait { local.directory == downloads.path && !local.busy }
        remote.onUpload?([file])
        browser.setCompactQueueExpanded(true)
        XCTAssertTrue(browser.compactQueueExpanded)
        browser.restoreWindow(); browser.present()
        XCTAssertFalse(browser.isEmbedded); XCTAssertEqual(browser.generation, f.session.inputGeneration)
        let uploaded = remoteDirectory.appendingPathComponent(name)
        try await f.wait { FileManager.default.fileExists(atPath: uploaded.path) }
        XCTAssertEqual(try Data(contentsOf: uploaded), bytes)
        try await f.wait { browser.transferRows.first?.values[2].contains(L10n.text("sftp.job.completed")) == true }
        try await f.wait { !local.busy && !remote.busy }
        remote.onDownload?([SFTPRemotePath(uploaded.path)])
        let downloaded = downloads.appendingPathComponent(name)
        try await f.wait { FileManager.default.fileExists(atPath: downloaded.path) }
        XCTAssertEqual(try Data(contentsOf: downloaded), bytes)
        try await f.wait { browser.transferRows.count == 2 && browser.transferRows.allSatisfy { $0.values[2].contains(L10n.text("sftp.job.completed")) } }
        workspace.toolPanels.applyPreset(.operations)
        XCTAssertTrue(workspace.toolPanels.filesBrowser === browser)
        browser.setCompactQueueExpanded(false); browser.setCompactLocalVisible(true)
        XCTAssertTrue(browser.compactLocalVisible)
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        for pane in [local, remote] {
            for button in descendants(pane).compactMap({ $0 as? NSButton }).filter({ !$0.isHiddenOrHasHiddenAncestor }) {
                let rect = button.convert(button.bounds, to: pane)
                XCTAssertGreaterThanOrEqual(rect.minX, -1, button.title)
                XCTAssertLessThanOrEqual(rect.maxX, pane.bounds.width + 1, button.title)
            }
        }
        browser.setCompactLocalVisible(false)
        XCTAssertEqual(browser.transferRows.count, 2)
        XCTAssertEqual(f.session.state, .connected)
    }
    func testProcessConsumersShareCacheCancelOnlyLastConsumerAndRejectLateResult() async throws {
        let f = try await fixture()
        var calls: [ResourceMonitor.Completion] = [], cancellations = 0
        let service = ProcessSnapshotService(schedulesAutomatically: false) { _, done in
            calls.append(done); return { cancellations += 1 }
        }
        let first = UUID(), second = UUID()
        service.observe(f.session, consumer: first); service.observe(f.session, consumer: second)
        XCTAssertEqual(calls.count, 1)
        calls[0](.success(Data("123\tstart\tuser\t7.5\t2048\t/usr/bin/test\n".utf8)))
        XCTAssertEqual(service.snapshot(for: f.session).entries.first?.pid, 123)
        service.observe(f.session, consumer: first); XCTAssertEqual(calls.count, 1)
        service.tick(now: Date().addingTimeInterval(6)); XCTAssertEqual(calls.count, 2)
        service.release(first); XCTAssertEqual(cancellations, 0)
        service.release(second); XCTAssertEqual(cancellations, 1)
        calls[1](.success(Data("999\tstart\tuser\t10\t2048\tstale\n".utf8)))
        XCTAssertEqual(service.snapshot(for: f.session).entries.first?.pid, 123)
        service.observe(f.session, consumer: first)
        XCTAssertEqual(calls.count, 3)
        f.session.reconnect(); try await f.wait { f.session.state == .connected }
        service.observe(f.session, consumer: first)
        calls[2](.success(Data("888\tstart\tuser\t10\t2048\told-generation\n".utf8)))
        XCTAssertTrue(service.snapshot(for: f.session).entries.isEmpty)
        service.release(first)
    }
    func testTopProcessesCollapseStopsDemandAndSortUsesSharedSnapshot() async throws {
        let f = try await fixture()
        var calls: [ResourceMonitor.Completion] = []
        let service = ProcessSnapshotService(schedulesAutomatically: false) { _, done in calls.append(done); return {} }
        let inspector = ResourceInspectorController(sessionProvider: { f.session }, processes: service)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = inspector; window.makeKeyAndOrderFront(nil)
        defer { inspector.viewWillDisappear(); window.close() }
        inspector.updateProcesses(); XCTAssertEqual(calls.count, 1, "可见进程卡片默认采集")
        let toggle = try XCTUnwrap(descendants(inspector.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.Resources.Processes" })
        calls[0](.success(Data("123\tstart\tuser\t7.5\t2048\t/usr/bin/test\n456\tstart\tuser\t1\t9999\t/usr/bin/large\n".utf8)))
        let table = try XCTUnwrap(descendants(inspector.view).compactMap { $0 as? NSTableView }.first { $0.identifier?.rawValue == "Docklark.Resources.TopProcesses" })
        let delegate = try XCTUnwrap(table.delegate)
        func firstPID() -> String? { (delegate.tableView?(table, viewFor: table.tableColumns[0], row: 0) as? NSTextField)?.stringValue }
        XCTAssertEqual(firstPID(), "123")
        let sort = try XCTUnwrap(descendants(inspector.view).compactMap { $0 as? NSSegmentedControl }.first { $0.segmentCount == 2 })
        sort.selectedSegment = 1; inspector.updateProcesses()
        XCTAssertEqual(firstPID(), "456")
        toggle.performClick(nil); service.tick(now: Date().addingTimeInterval(6)); XCTAssertEqual(calls.count, 1)
        toggle.performClick(nil); inspector.updateProcesses(); XCTAssertEqual(firstPID(), "456")
    }
    func testLargeFontShortWindowTabChangesAndLayoutDoNotSendOrRetargetInput() async throws {
        let f = try await fixture(), workspace = workspace(f)
        defer { workspace.window?.close() }
        workspace.focusSelected()
        let responder = workspace.window?.firstResponder, sentAt = f.session.activity.state.lastSentAt
        workspace.toolPanels.applyPreset(.operations)
        XCTAssertTrue(workspace.window?.firstResponder === responder)
        let original = try XCTUnwrap(workspace.toolPanels.filesBrowser)
        workspace.addHomeTab()
        XCTAssertFalse(workspace.toolPanels.filesVisible)
        workspace.select(f.session.id)
        XCTAssertTrue(workspace.toolPanels.filesBrowser === original)
        f.session.terminal.font = .monospacedSystemFont(ofSize: 24, weight: .regular)
        workspace.applyViewPreferences(); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(workspace.toolPanels.filesVisible)
        f.session.terminal.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        workspace.applyViewPreferences(); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await f.wait { workspace.toolPanels.filesVisible }
        workspace.window?.setContentSize(NSSize(width: 1280, height: 630))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(workspace.toolPanels.filesVisible)
        XCTAssertEqual(f.session.activity.state.lastSentAt, sentAt, "Layout changes must not write terminal input")
        XCTAssertEqual(f.session.state, .connected)
    }
    func testInspectorKeepsConnectionStateAcrossMonitoringFailurePauseResumeAndDisconnect() async throws {
        let f = try await fixture()
        let suite = "Docklark.InspectorState." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ResourceMonitorPreferences(defaults: defaults)
        var requests: [ResourceMonitor.Completion] = []
        let service = SessionMonitoringService(preferences: preferences, schedulesAutomatically: false, makeMonitor: {
            ResourceMonitor(schedulesAutomatically: false) { _, done in requests.append(done); return {} }
        }, diskRunner: { _, _ in {} })
        service.register(f.session)
        service.monitor(for: f.session).refreshNow()
        let inspector = ResourceInspectorController(sessionProvider: { f.session }, monitoring: service)
        let state = try XCTUnwrap(descendants(inspector.view).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "Docklark.Resources.State" })
        let bar = try XCTUnwrap(descendants(inspector.view).compactMap { $0 as? ResourceMonitorBar }.first)
        let sample = Data("""
        DOCKLARK_METRICS_V1
        host loopback
        cpu 100 0 20 800 0 0 0 0
        btime 1700000000
        MemTotal: 1000 kB
        MemAvailable: 400 kB
        SwapTotal: 0 kB
        SwapFree: 0 kB
        load 0.1 0.2 0.3
        uptime 100
        cores 1
        DOCKLARK_METRICS_END
        """.utf8)
        try XCTUnwrap(requests.last)(.success(sample)); inspector.update()
        XCTAssertEqual(bar.stateField.stringValue, "●")
        service.monitor(for: f.session).refreshNow()
        try XCTUnwrap(requests.last)(.failure(.timeout)); inspector.update()
        XCTAssertTrue(state.stringValue.contains(toolText("采集失败", "Collection failed")))
        XCTAssertEqual(bar.stateField.stringValue, "●")
        preferences.setEnabled(false); inspector.update()
        XCTAssertTrue(state.stringValue.contains(toolText("监控已暂停", "Monitoring paused")))
        XCTAssertEqual(bar.stateField.stringValue, "●")
        preferences.setEnabled(true); service.monitor(for: f.session).refreshNow()
        try XCTUnwrap(requests.last)(.success(sample)); inspector.update()
        XCTAssertFalse(state.stringValue.contains(toolText("采集失败", "Collection failed")))
        f.session.close(); inspector.update()
        XCTAssertEqual(bar.stateField.stringValue, "○")
        XCTAssertFalse(bar.connectionStateField.stringValue == L10n.text("resource_monitor_bar.connected"))
    }
}
