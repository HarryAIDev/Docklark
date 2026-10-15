import Foundation
import XCTest
@testable import SessionCore

func metricsFixture(cpu: String = "100 20 30 800 40 5 5 0 50 10", uptime: String = "1234.50",
                    host: String = "ops-host", boot: String = "1700000000") -> Data {
    Data("""
    login banner (not a metric)
    DOCKLARK_METRICS_V1
    host \(host)
    cpu \(cpu)
    btime \(boot)
    MemTotal: 1000 kB
    MemFree: 100 kB
    MemAvailable: 400 kB
    Buffers: 50 kB
    Cached: 300 kB
    SReclaimable: 60 kB
    Shmem: 10 kB
    SwapTotal: 1024 kB
    SwapFree: 512 kB
    load 1.50 2.25 0.80
    uptime \(uptime)
    cores 8
    DOCKLARK_METRICS_END
    """.utf8)
}

final class RemoteMetricsTests: XCTestCase {
    func testMemorySwapLoadAndUptime() throws {
        let sample = try RemoteMetricsSample.parse(metricsFixture())
        XCTAssertEqual(sample.memoryUsedKiB, 600); XCTAssertEqual(sample.memoryPercent, 60)
        XCTAssertEqual(sample.swapUsedKiB, 512); XCTAssertEqual(sample.swapPercent, 50)
        XCTAssertEqual(sample.load, [1.5, 2.25, 0.8]); XCTAssertEqual(sample.cpuCount, 8)
        XCTAssertEqual(sample.uptimeLabel, L10n.text("remote_metrics.h_m", "0", "20")); XCTAssertFalse(sample.memoryIsEstimated)
    }
    func testCPUUsesIntervalDeltaAndDoesNotDoubleCountGuestTime() throws {
        let first = try RemoteMetricsSample.parse(metricsFixture())
        let second = try RemoteMetricsSample.parse(metricsFixture(cpu: "150 20 40 930 50 5 5 0 75 10", uptime: "1239.5"))
        XCTAssertNil(first.cpuPercent(since: nil))
        XCTAssertEqual(try XCTUnwrap(second.cpuPercent(since: first)), 30, accuracy: 0.001)
    }
    func testCPUCounterResetRebootHostChangeAndZeroIntervalNeedNewBaseline() throws {
        let first = try RemoteMetricsSample.parse(metricsFixture())
        for fixture in [metricsFixture(cpu: "1 0 0 0", uptime: "1240"), metricsFixture(uptime: "1240", boot: "1700001000"),
                        metricsFixture(uptime: "1240", host: "other"), metricsFixture(), metricsFixture(uptime: "1")] {
            XCTAssertNil(try RemoteMetricsSample.parse(fixture).cpuPercent(since: first))
        }
    }
    func testOldKernelMemoryFallbackIsExplicitlyEstimated() throws {
        let text = String(decoding: metricsFixture(), as: UTF8.self).replacingOccurrences(of: "MemAvailable: 400 kB\n", with: "")
        let sample = try RemoteMetricsSample.parse(Data(text.utf8))
        XCTAssertTrue(sample.memoryIsEstimated); XCTAssertEqual(sample.memoryUsedKiB, 500)
    }
    func testNoSwapIsNotReportedAsZeroPercentEnabledSwap() throws {
        let text = String(decoding: metricsFixture(), as: UTF8.self)
            .replacingOccurrences(of: "SwapTotal: 1024", with: "SwapTotal: 0")
            .replacingOccurrences(of: "SwapFree: 512", with: "SwapFree: 0")
        XCTAssertNil(try RemoteMetricsSample.parse(Data(text.utf8)).swapPercent)
    }
    func testMissingDuplicateTruncatedMalformedAndOverflowSamplesAreRejected() {
        let original = String(decoding: metricsFixture(), as: UTF8.self)
        for text in [original.replacingOccurrences(of: "MemTotal: 1000 kB\n", with: ""),
                     original + "\nDOCKLARK_METRICS_V1", original.replacingOccurrences(of: "DOCKLARK_METRICS_END", with: ""),
                     original.replacingOccurrences(of: "MemTotal: 1000", with: "MemTotal: 0"),
                     original.replacingOccurrences(of: "SwapFree: 512", with: "SwapFree: 2048"),
                     original.replacingOccurrences(of: "MemAvailable: 400", with: "MemAvailable: 9999"),
                     original.replacingOccurrences(of: "uptime 1234.50", with: "uptime NaN"),
                     original.replacingOccurrences(of: "cores 8", with: "cores -8"),
                     original.replacingOccurrences(of: "cores 8", with: "cores 8\ncores 8"),
                     original.replacingOccurrences(of: "host ops-host", with: "host \u{1b}[31mhost"),
                     original.replacingOccurrences(of: "MemTotal: 1000", with: "MemTotal: 18446744073709551615"),
                     original.replacingOccurrences(of: "load 1.50", with: "load inf")] {
            XCTAssertThrowsError(try RemoteMetricsSample.parse(Data(text.utf8)))
        }
        XCTAssertThrowsError(try RemoteMetricsSample.parse(Data(repeating: 65, count: 65537)))
        XCTAssertThrowsError(try RemoteMetricsSample.parse(Data([0xff, 0xfe])))
    }
    func testTargetValidationAndFailClosedMultiplexArguments() throws {
        let target = try RemoteMonitorTarget(generation: UUID(), socketPath: "/tmp/docklark-test/m-1", host: "server.example", port: 2222, username: "ops")
        let args = target.arguments
        for option in ["ProxyCommand=/usr/bin/false", "BatchMode=yes", "RequestTTY=no", "ClearAllForwardings=yes", "StrictHostKeyChecking=yes"] {
            XCTAssertTrue(args.contains(option))
        }
        XCTAssertEqual(Array(args.prefix(4)), ["-F", "/dev/null", "-S", target.socketPath])
        XCTAssertEqual(Array(args.suffix(3)), ["--", "server.example", RemoteMetricsCommand.remoteCommand])
        XCTAssertFalse(args.contains("-tt")); XCTAssertFalse(args.contains("-i"))
        for socket in ["/tmp/shared", "/tmp/docklark-test/m-%h", "/tmp/docklark-test/m-$(id)", "/tmp/docklark-test/m-../../x"] {
            XCTAssertThrowsError(try RemoteMonitorTarget(generation: UUID(), socketPath: socket, host: "server.example", port: 22, username: "ops"))
        }
        for host in ["-oProxyCommand=id", "host;id", "host\nfoo"] {
            XCTAssertThrowsError(try RemoteMonitorTarget(generation: UUID(), socketPath: target.socketPath, host: host, port: 22, username: "ops"))
        }
    }
    func testMasterDoesNotPersistAndHasUniqueSocketPerGeneration() {
        let first = RemoteMetricsCommand.masterOptions(socketPath: "/tmp/docklark-one/m-1")
        let second = RemoteMetricsCommand.masterOptions(socketPath: "/tmp/docklark-one/m-2")
        XCTAssertTrue(first.contains("ControlPersist=no")); XCTAssertNotEqual(first, second)
    }
}
