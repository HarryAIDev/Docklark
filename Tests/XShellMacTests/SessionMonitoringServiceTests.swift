import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SessionMonitoringServiceTests: XCTestCase {
    private final class Requests {
        var metrics: [ResourceMonitor.Completion] = []
        var disks: [ResourceMonitor.Completion] = []
        var metricCancellations = 0
        var diskCancellations = 0
    }
    private func fixture() throws -> TerminalFixture {
        let fixture = try TerminalFixture()
        addTeardownBlock { await fixture.cleanup() }
        return fixture
    }
    private func service() throws -> (SessionMonitoringService, ResourceMonitorPreferences, Requests) {
        let suite = "Docklark.BackgroundMonitor." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let preferences = ResourceMonitorPreferences(defaults: defaults), requests = Requests()
        let service = SessionMonitoringService(preferences: preferences, makeMonitor: {
            ResourceMonitor(schedulesAutomatically: false) { _, done in
                requests.metrics.append(done)
                return { requests.metricCancellations += 1 }
            }
        }, diskRunner: { _, done in
            requests.disks.append(done)
            return { requests.diskCancellations += 1 }
        })
        return (service, preferences, requests)
    }
    private func connect(_ f: TerminalFixture, forceCommand: Bool = true) async throws {
        try await f.local()
        let port = try f.startServer(forceCommand: forceCommand)
        try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port))
        try await f.wait { f.session.state == .connected }
    }
    private func sample(_ uptime: Int = 100, received: Int = 1000) -> Data {
        Data("""
        DOCKLARK_METRICS_V1
        host test-host
        cpu \(uptime) 0 0 900 0 0 0 0
        btime 1700000000
        MemTotal: 1000 kB
        MemAvailable: 400 kB
        SwapTotal: 0 kB
        SwapFree: 0 kB
        load 0.1 0.2 0.3
        uptime \(uptime)
        cores 1
        DOCKLARK_METRICS_END
        DOCKLARK_EXT_V1
        net\teth0\t\(received)\t1000\t
        route\teth0
        DOCKLARK_EXT_END
        """.utf8)
    }
    func testBackgroundAuthenticationHiddenWindowAndTransferKeepSameSampler() async throws {
        let f = try fixture(), (service, _, requests) = try service()
        service.register(f.session)
        XCTAssertTrue(requests.metrics.isEmpty)
        // There is no visible pane or inspector and authentication completes in the background.
        XCTAssertFalse(f.window.isVisible)
        try await connect(f)
        let monitor = service.monitor(for: f.session)
        monitor.refreshNow(); requests.metrics[0](.success(sample()))
        XCTAssertTrue(service.hasBackgroundActivity)
        XCTAssertEqual(requests.disks.count, 1)
        f.window.makeKeyAndOrderFront(nil); f.window.miniaturize(nil)
        service.refresh(); monitor.refreshNow(); requests.metrics[1](.success(sample(105, received: 2000)))
        f.window.deminiaturize(nil); f.window.orderOut(nil)
        service.register(f.session) // Rebinding/moving a session must not replace its sampler.
        XCTAssertTrue(monitor === service.monitor(for: f.session))
        let header = ZCodec.header(ZHeader(.rqinit)).map { String(format: "\\%03o", $0) }.joined()
        f.type("stty raw -echo; printf '\(header)'; sleep 10\r")
        try await f.wait { f.session.isTransferring }
        service.refresh(); monitor.refreshNow(); requests.metrics[2](.success(sample(110, received: 3000)))
        XCTAssertEqual(monitor.presentation.history.points.count, 3)
        XCTAssertEqual(monitor.presentation.networkRates["eth0"]?.received, 200)
        XCTAssertFalse(monitor.presentation.isStale)
        XCTAssertEqual(requests.metricCancellations, 0)
        XCTAssertEqual(requests.diskCancellations, 0)
        f.session.close()
        XCTAssertFalse(service.hasBackgroundActivity)
    }
    func testTabChangesAndCrossWindowMovesKeepCollectionAndHistory() async throws {
        let f = try fixture(), (service, _, requests) = try service()
        service.register(f.session); try await connect(f)
        let suite = "Docklark.MovingMonitor." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = WorkspaceViewPreferences(defaults: defaults)
        preferences.setVisible(.monitor, false)
        let store = CatalogStore(url: f.directory.appendingPathComponent("moving-catalog.json"))
        let source = SessionWindowController(store: store, allowsConnections: false, showsStartPage: false, viewPreferences: preferences)
        let destination = SessionWindowController(store: store, allowsConnections: false, showsStartPage: false, viewPreferences: preferences)
        defer {
            f.session.close(); source.window?.close(); destination.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        var layout = source.layout; layout.insert(f.session.id, in: layout.activePane)
        source.applyMovedLayout(layout, receiving: .ssh(f.session))
        let shared = SessionMonitoringService.shared.monitor(for: f.session)
        let monitor = service.monitor(for: f.session)
        monitor.refreshNow(); requests.metrics[0](.success(sample()))
        source.addHomeTab()
        XCTAssertNil(source.selected)
        monitor.refreshNow(); requests.metrics[1](.success(sample(105)))
        XCTAssertTrue(SessionMoveCoordinator.shared.move(f.session.id, from: source, to: destination, pane: destination.layout.activePane))
        XCTAssertTrue(SessionMonitoringService.shared.monitor(for: f.session) === shared)
        XCTAssertTrue(service.monitor(for: f.session) === monitor)
        destination.window?.orderOut(nil)
        monitor.refreshNow(); requests.metrics[2](.success(sample(110)))
        XCTAssertEqual(monitor.presentation.history.points.filter { $0.memory != nil }.count, 3)
        XCTAssertEqual(requests.metricCancellations, 0)
    }
    func testPauseSleepDisconnectAndReconnectCancelAndRejectLateReplies() async throws {
        let f = try fixture(), (service, preferences, requests) = try service()
        service.register(f.session)
        try await connect(f)
        let monitor = service.monitor(for: f.session)
        monitor.refreshNow(); requests.metrics[0](.success(sample()))
        let firstDisk = requests.disks[0]
        monitor.refreshNow()
        preferences.setEnabled(false)
        XCTAssertFalse(service.hasBackgroundActivity)
        XCTAssertEqual(requests.metricCancellations, 1); XCTAssertEqual(requests.diskCancellations, 1)
        requests.metrics[1](.success(sample(105)))
        firstDisk(.failure(.timeout))
        XCTAssertNil(service.presentation(for: f.session).filesystemError)
        XCTAssertEqual(monitor.presentation.sample?.uptime, 100)
        preferences.setEnabled(true)
        XCTAssertTrue(service.hasBackgroundActivity)
        monitor.refreshNow(); requests.metrics[2](.success(sample(110)))
        XCTAssertNil(monitor.presentation.cpuPercent)
        XCTAssertGreaterThan(monitor.presentation.history.points.count, 1)
        let diskAfterResume = requests.disks.last!
        monitor.refreshNow(); service.setSleeping(true)
        XCTAssertFalse(service.hasBackgroundActivity); XCTAssertFalse(monitor.isCollecting)
        diskAfterResume(.failure(.timeout))
        XCTAssertNil(service.presentation(for: f.session).filesystemError)
        service.setSleeping(false)
        XCTAssertTrue(monitor === service.monitor(for: f.session)); XCTAssertTrue(service.hasBackgroundActivity)
        monitor.refreshNow()
        let oldReply = requests.metrics.last!
        f.session.disconnect()
        XCTAssertFalse(monitor.isCollecting); XCTAssertFalse(service.hasBackgroundActivity)
        oldReply(.success(sample(120)))
        XCTAssertEqual(monitor.presentation.sample?.uptime, 110)
        try await f.wait { f.session.state == .local }
        f.session.reconnect(); try await f.wait { f.session.state == .connected }
        let newMonitor = service.monitor(for: f.session)
        XCTAssertFalse(newMonitor === monitor); XCTAssertNil(newMonitor.presentation.sample)
        oldReply(.success(sample(130)))
        XCTAssertNil(newMonitor.presentation.sample)
        newMonitor.refreshNow(); requests.metrics.last?(.success(sample(140)))
        XCTAssertEqual(newMonitor.presentation.sample?.uptime, 140)
        f.session.close(); XCTAssertFalse(newMonitor.isCollecting)
        XCTAssertFalse(service.hasBackgroundActivity)
    }
    func testRealLoopbackSSHCollectsWhileWindowIsHidden() async throws {
        let f = try fixture()
        let suite = "Docklark.RealBackgroundMonitor." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ResourceMonitorPreferences(defaults: defaults)
        preferences.setInterval(1)
        let service = SessionMonitoringService(preferences: preferences)
        service.register(f.session)
        try await connect(f, forceCommand: false)
        XCTAssertFalse(f.window.isVisible)
        try await f.wait { service.presentation(for: f.session).history.points.filter { $0.memory != nil }.count >= 3 }
        let value = service.presentation(for: f.session)
        XCTAssertEqual(value.sample?.platform, .macOS)
        XCTAssertNotNil(value.cpuPercent)
        XCTAssertFalse(value.isStale)
        XCTAssertFalse(value.networkHistory.isEmpty)
        XCTAssertTrue(service.hasBackgroundActivity)
        let count = value.history.points.filter { $0.memory != nil }.count
        let header = ZCodec.header(ZHeader(.rqinit)).map { String(format: "\\%03o", $0) }.joined()
        f.type("stty raw -echo; printf '\(header)'; sleep 10\r")
        try await f.wait { f.session.isTransferring }
        try await f.wait { service.presentation(for: f.session).history.points.filter { $0.memory != nil }.count > count }
        XCTAssertTrue(f.session.isTransferring)
        XCTAssertFalse(service.presentation(for: f.session).isStale)
        f.session.close(); XCTAssertFalse(service.hasBackgroundActivity)
    }
}
