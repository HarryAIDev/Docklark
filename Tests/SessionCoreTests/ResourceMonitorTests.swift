import Foundation
import XCTest
@testable import SessionCore

@MainActor
final class ResourceMonitorTests: XCTestCase {
    private func target() throws -> RemoteMonitorTarget {
        try RemoteMonitorTarget(generation: UUID(), socketPath: "/tmp/docklark-test/m-1", host: "example.test", port: 22, username: "ops")
    }
    func testDefaultIntervalPersistenceValidationAndPause() async throws {
        let suite = "Docklark.Monitor.Tests.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ResourceMonitorPreferences(defaults: defaults)
        XCTAssertEqual(settings.interval, 5); XCTAssertTrue(settings.isEnabled)
        XCTAssertTrue(settings.setInterval(17)); settings.setEnabled(false)
        let reloaded = ResourceMonitorPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.interval, 17); XCTAssertFalse(reloaded.isEnabled)
        for invalid in [0, -1, 3601, Int.max] { XCTAssertFalse(settings.setInterval(invalid)) }
        XCTAssertEqual(settings.interval, 17)
        defaults.set(-2, forKey: "Docklark.ResourceMonitor.IntervalSeconds")
        XCTAssertEqual(settings.interval, 5)
    }
    func testRequestsNeverOverlapAndConfigurationRefreshDoesNotRestartThem() async throws {
        var replies: [ResourceMonitor.Completion] = [], cancellations = 0
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, done in replies.append(done); return { cancellations += 1 } }
        let entry = try target()
        monitor.configure(target: entry, interval: 5, enabled: true, idleReason: "test")
        monitor.refreshNow(); monitor.refreshNow()
        monitor.configure(target: entry, interval: 5, enabled: true, idleReason: "test")
        XCTAssertEqual(replies.count, 1); XCTAssertTrue(monitor.isCollecting); XCTAssertEqual(cancellations, 0)
        replies[0](.success(metricsFixture())); XCTAssertFalse(monitor.isCollecting)
        XCTAssertNotNil(monitor.presentation.sample); XCTAssertNil(monitor.presentation.cpuPercent)
        monitor.refreshNow(); XCTAssertEqual(replies.count, 2)
        replies[1](.success(metricsFixture(cpu: "150 20 40 930 50 5 5 0 75 10", uptime: "1239.5")))
        XCTAssertEqual(try XCTUnwrap(monitor.presentation.cpuPercent), 30, accuracy: 0.001)
    }
    func testSwitchReconnectAndStopDiscardLateReplies() async throws {
        var replies: [ResourceMonitor.Completion] = [], cancellations = 0
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, done in replies.append(done); return { cancellations += 1 } }
        monitor.configure(target: try target(), interval: 5, enabled: true, idleReason: "test"); monitor.refreshNow()
        monitor.configure(target: try target(), interval: 5, enabled: true, idleReason: "test")
        XCTAssertEqual(cancellations, 1)
        replies[0](.success(metricsFixture())); XCTAssertNil(monitor.presentation.sample)
        monitor.refreshNow(); monitor.stop()
        replies[1](.success(metricsFixture())); XCTAssertNil(monitor.presentation.sample)
        monitor.refreshNow(); XCTAssertEqual(replies.count, 2)
    }
    func testIntervalChangeAndPauseCancelInflightSampling() async throws {
        var requests = 0, cancellations = 0
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, _ in requests += 1; return { cancellations += 1 } }
        let entry = try target()
        monitor.configure(target: entry, interval: 5, enabled: true, idleReason: "test"); monitor.refreshNow()
        monitor.configure(target: entry, interval: 17, enabled: true, idleReason: "test")
        XCTAssertEqual(cancellations, 1)
        monitor.refreshNow(); monitor.configure(target: entry, interval: 17, enabled: false, idleReason: "test")
        XCTAssertEqual(cancellations, 2); monitor.refreshNow(); XCTAssertEqual(requests, 2)
        XCTAssertEqual(monitor.presentation.message, L10n.text("resource_monitor.monitoring_paused"))
    }
    func testFailureMarksOldDataStaleAndRecoveryNeedsNewCPUBaseline() async throws {
        var replies: [ResourceMonitor.Completion] = []
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, done in replies.append(done); return {} }
        monitor.configure(target: try target(), interval: 5, enabled: true, idleReason: "test")
        monitor.refreshNow(); replies[0](.success(metricsFixture()))
        let date = monitor.presentation.updatedAt
        monitor.refreshNow(); replies[1](.failure(.timeout))
        XCTAssertTrue(monitor.presentation.isStale); XCTAssertEqual(monitor.presentation.updatedAt, date)
        monitor.refreshNow(); replies[2](.success(metricsFixture(uptime: "1240")))
        XCTAssertFalse(monitor.presentation.isStale); XCTAssertNil(monitor.presentation.cpuPercent)
    }
    func testHiddenPaneDoesNotCollectOrPublishAnInflightResult() async throws {
        var visible = false, replies: [ResourceMonitor.Completion] = []
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, done in replies.append(done); return {} }
        monitor.canPoll = { visible }
        monitor.configure(target: try target(), interval: 5, enabled: true, idleReason: "test")
        monitor.refreshNow(); XCTAssertTrue(replies.isEmpty)
        visible = true; monitor.refreshNow(); visible = false; replies[0](.success(metricsFixture()))
        XCTAssertNil(monitor.presentation.sample)
    }
    func testAutomaticTimerRespectsInterval() async throws {
        var calls = 0
        let monitor = ResourceMonitor { _, done in
            calls += 1
            Task { @MainActor in done(.success(metricsFixture(uptime: String(1234 + calls)))) }
            return {}
        }
        monitor.configure(target: try target(), interval: 1, enabled: true, idleReason: "test")
        XCTAssertEqual(calls, 1)
        try await Task.sleep(for: .milliseconds(300)); XCTAssertEqual(calls, 1)
        try await Task.sleep(for: .milliseconds(950)); XCTAssertEqual(calls, 2)
        monitor.stop()
    }
}
