import Foundation
import XCTest
@testable import SessionCore

final class DarwinMetricsTests: XCTestCase {
    private var sampleText: String {
        """
        DOCKLARK_METRICS_DARWIN_V1
        host mac-fixture
        cores 12
        btime 1700000000
        uptime 86400
        memoryTotalKiB 25165824
        memoryUsedKiB 6291456
        swapTotalKiB 2097152
        swapUsedKiB 524288
        load 1.25 2.50 3.75
        cpuPercent 37.5
        DOCKLARK_METRICS_END
        """
    }
    private func parse(_ text: String) throws -> RemoteMetricsSample { try RemoteMetricsSample.parse(Data(text.utf8)) }
    func testDarwinSnapshotHasItsOwnCPUWindowAndEstimatedMemory() throws {
        let sample = try parse(sampleText)
        XCTAssertEqual(sample.platform, .macOS); XCTAssertEqual(sample.cpuCount, 12)
        XCTAssertEqual(sample.cpuPercent(since: nil), 37.5)
        XCTAssertEqual(sample.memoryPercent, 25, accuracy: 0.01)
        XCTAssertEqual(sample.swapPercent, 25); XCTAssertTrue(sample.memoryIsEstimated)
        XCTAssertEqual(sample.uptimeLabel, L10n.text("remote_metrics.d_h", "1", "0"))
    }
    func testDarwinNoSwapIsNotShownAsEnabled() throws {
        let sample = try parse(sampleText.replacingOccurrences(of: "swapTotalKiB 2097152", with: "swapTotalKiB 0")
            .replacingOccurrences(of: "swapUsedKiB 524288", with: "swapUsedKiB 0"))
        XCTAssertNil(sample.swapPercent)
    }
    func testDuplicateMissingAndUnknownFieldsAreRejected() {
        for text in [sampleText + "\nDOCKLARK_METRICS_END", sampleText + "\nDOCKLARK_METRICS_DARWIN_V1",
                     sampleText.replacingOccurrences(of: "cores 12", with: "cores 12\ncores 12"),
                     sampleText.replacingOccurrences(of: "cores 12\n", with: ""),
                     sampleText.replacingOccurrences(of: "cores 12", with: "cores 12\nunknown 1") ] {
            XCTAssertThrowsError(try parse(text))
        }
    }
    func testInvalidNumericRangesNeverReachTheUI() {
        for (old, new) in [("cpuPercent 37.5", "cpuPercent 101"), ("cpuPercent 37.5", "cpuPercent nan"),
                           ("cpuPercent 37.5", "cpuPercent -1"), ("cores 12", "cores 0"),
                           ("memoryUsedKiB 6291456", "memoryUsedKiB 25165825"),
                           ("swapUsedKiB 524288", "swapUsedKiB 2097153"),
                           ("memoryTotalKiB 25165824", "memoryTotalKiB 18446744073709551615"),
                           ("uptime 86400", "uptime 1000000000001"), ("load 1.25 2.50 3.75", "load 1 2 infinity")] {
            XCTAssertThrowsError(try parse(sampleText.replacingOccurrences(of: old, with: new)), new)
        }
    }
    func testMixedPlatformsAndUnsafeHostnamesAreRejected() {
        XCTAssertThrowsError(try parse("DOCKLARK_METRICS_V1\n" + sampleText))
        XCTAssertThrowsError(try parse(sampleText.replacingOccurrences(of: "mac-fixture", with: "bad\u{07}")))
        XCTAssertThrowsError(try parse(sampleText.replacingOccurrences(of: "mac-fixture", with: String(repeating: "a", count: 254))))
        XCTAssertThrowsError(try RemoteMetricsSample.parse(Data([255, 254])))
        XCTAssertThrowsError(try parse(String(repeating: "x", count: RemoteMetricsCommand.maximumBytes + 1)))
    }
    func testLinuxCPUAndMemoryRulesArePreserved() throws {
        let fixture = """
        DOCKLARK_METRICS_V1
        host linux-fixture
        btime 1700000000
        cpu 100 0 50 850 0 0 0 0 0 0
        cores 4
        uptime 1000
        load 1.0 2.0 3.0
        MemTotal: 8000 kB
        MemAvailable: 6000 kB
        SwapTotal: 1000 kB
        SwapFree: 750 kB
        DOCKLARK_METRICS_END
        """
        let first = try parse(fixture)
        let second = try parse(fixture.replacingOccurrences(of: "100 0 50 850", with: "120 0 60 920").replacingOccurrences(of: "uptime 1000", with: "uptime 1005"))
        XCTAssertEqual(first.platform, .linux); XCTAssertFalse(first.memoryIsEstimated)
        XCTAssertEqual(first.memoryPercent, 25, accuracy: 0.001)
        XCTAssertNil(first.cpuPercent(since: nil)); XCTAssertEqual(second.cpuPercent(since: first), 30)
        XCTAssertNil(second.cpuPercent(since: try parse(sampleText)))
    }
    private func run(_ script: String) throws -> (Int32, Data) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", script]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        return (process.terminationStatus, data)
    }
    func testCollectorRunsOnActualHostOperatingSystem() throws {
        #if os(Linux) || os(macOS)
        let (status, data) = try run(RemoteMetricsCommand.script)
        XCTAssertEqual(status, 0)
        let sample = try RemoteMetricsSample.parse(data)
        #if os(Linux)
        XCTAssertEqual(sample.platform, .linux)
        #else
        XCTAssertEqual(sample.platform, .macOS)
        #endif
        XCTAssertGreaterThan(sample.memoryTotalKiB, 0); XCTAssertGreaterThan(sample.cpuCount, 0)
        #else
        throw XCTSkip("此采集器仅支持 Linux 和 macOS")
        #endif
    }
    // These fixtures execute the real collector's awk programs on deterministic command output.
    // They do NOT substitute for running /usr/bin/top, vm_stat and sysctl on an actual Mac.
    private func runFixture(pageSize: Int = 16384, invalidPages: Bool = false, oneCPU: Bool = false,
                            swapText: String = "total = 2.00G used = 512.00M free = 1.50G (encrypted)") throws -> (Int32, Data) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-metrics-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        func executable(_ name: String, _ script: String) throws -> String {
            let url = directory.appendingPathComponent(name)
            try ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return quote(url.path)
        }
        let sysctl = try executable("sysctl", """
        case "$2" in
          kern.hostname) echo mac-fixture;;
          hw.logicalcpu) echo 12;;
          hw.memsize) echo 25769803776;;
          kern.boottime) echo '{ sec = 1700000000, usec = 0 } Tue Nov 14 00:00:00 2023';;
          vm.swapusage) printf '%s\\n' \(quote(swapText));;
          vm.loadavg) echo '{ 1.25 2.50 3.75 }';;
          *) exit 65;;
        esac
        """)
        let pages = """
        Mach Virtual Memory Statistics: (page size of \(pageSize) bytes)
        Pages free: 100.
        Pages active: \(invalidPages ? "broken" : "1000.")
        Pages inactive: 500.
        Pages wired down: 200.
        Pages occupied by compressor: 300.
        """
        let vmstat = try executable("vm_stat", "printf '%s\\n' " + quote(pages))
        let first = "CPU usage: 90.0% user, 5.0% sys, 5.0% idle\n"
        let second = oneCPU ? "" : "CPU usage: 20.0% user, 17.5% sys, 62.5% idle\n"
        let top = try executable("top", "printf '%s\\n' " + quote(first + second))
        let date = try executable("date", "echo 1700086400")
        let script = DarwinMetricsCommand.script.replacingOccurrences(of: "/usr/sbin/sysctl", with: sysctl)
            .replacingOccurrences(of: "/usr/bin/vm_stat", with: vmstat).replacingOccurrences(of: "/usr/bin/top", with: top)
            .replacingOccurrences(of: "/bin/date", with: date)
        return try run(script)
    }
    func testDarwinCollectorUsesActualSixteenKiBPageSizeAndSecondCPUFrame() throws {
        let (status, data) = try runFixture(); XCTAssertEqual(status, 0)
        let sample = try RemoteMetricsSample.parse(data)
        XCTAssertEqual(sample.memoryUsedKiB, 24000)
        XCTAssertEqual(sample.cpuPercent(since: nil), 37.5)
        XCTAssertEqual(sample.swapTotalKiB, 2097152); XCTAssertEqual(sample.swapUsedKiB, 524288)
        XCTAssertEqual(sample.uptime, 86400)
    }
    func testDarwinCollectorUsesFourKiBPageSizeWithoutAssumingAppleSilicon() throws {
        let (status, data) = try runFixture(pageSize: 4096); XCTAssertEqual(status, 0)
        XCTAssertEqual(try RemoteMetricsSample.parse(data).memoryUsedKiB, 6000)
    }
    func testDarwinCollectorRejectsMalformedPagesAndFirstCPUFrameOnly() throws {
        let (badPages, _) = try runFixture(invalidPages: true)
        let (oneFrame, _) = try runFixture(oneCPU: true)
        XCTAssertEqual(badPages, 65); XCTAssertEqual(oneFrame, 65)
    }
    func testDarwinCollectorRejectsUnknownSwapUnitsAndAcceptsZeroSwap() throws {
        let (status, _) = try runFixture(swapText: "total = 2.0X used = 1.0X free = 1.0X")
        XCTAssertEqual(status, 65)
        let (ok, data) = try runFixture(swapText: "total = 0.00M used = 0.00M free = 0.00M")
        XCTAssertEqual(ok, 0); XCTAssertNil(try RemoteMetricsSample.parse(data).swapPercent)
    }
    func testCombinedCollectorUsesFixedPathAndLiteralRemoteQuoting() {
        XCTAssertTrue(RemoteMetricsCommand.script.hasPrefix("PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH"))
        XCTAssertTrue(RemoteMetricsCommand.script.contains("Linux)")); XCTAssertTrue(RemoteMetricsCommand.script.contains("Darwin)"))
        XCTAssertTrue(RemoteMetricsCommand.remoteCommand.hasPrefix("sh -c '"))
        XCTAssertFalse(RemoteMetricsCommand.script.contains("sudo"))
    }
}
