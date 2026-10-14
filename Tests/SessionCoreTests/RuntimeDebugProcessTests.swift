import Foundation
import XCTest
@testable import SessionCore

final class RuntimeDebugProcessTests: XCTestCase {
    private func startLog(_ level: RuntimeLog.Verbosity) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkDebugProcess-\(UUID())")
        RuntimeLog.shared.setVerbosity(level); try RuntimeLog.shared.start(directory: root)
        return root
    }
    private func stopLog(_ root: URL) {
        RuntimeLog.shared.stop(); RuntimeLog.shared.setVerbosity(.info)
        try? FileManager.default.removeItem(at: root)
    }
    private func records() throws -> [[String: Any]] {
        try String(decoding: RuntimeLog.shared.snapshot(), as: UTF8.self).split(separator: "\n").filter { $0.first == "{" }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }
    @MainActor
    private func run(_ script: String, timeout: TimeInterval = 3, maximumBytes: Int = 65536) async -> Result<Data, ResourceMonitorError> {
        await withCheckedContinuation { continuation in
            _ = MonitorProcess(executable: "/bin/sh", arguments: ["-c", script], timeout: timeout,
                               maximumBytes: maximumBytes) { continuation.resume(returning: $0) }
        }
    }
    @MainActor
    func testDebugMonitorRecordsEveryLaunchAndCompletion() async throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        for _ in 0..<3 { let result = await run("printf sample"); XCTAssertEqual(try result.get(), Data("sample".utf8)) }
        let events = try records().compactMap { $0["event"] as? String }
        XCTAssertEqual(events.filter { $0 == "process_preparing" }.count, 3)
        XCTAssertEqual(events.filter { $0 == "process_started" }.count, 3)
        XCTAssertEqual(events.filter { $0 == "process_completed" }.count, 3)
    }
    @MainActor
    func testInfoMonitorKeepsPollingSampled() async throws {
        let root = try startLog(.info); defer { stopLog(root) }
        for _ in 0..<3 { let result = await run("printf sample"); XCTAssertEqual(try result.get(), Data("sample".utf8)) }
        let events = try records().compactMap { $0["event"] as? String }
        XCTAssertFalse(events.contains("process_preparing"))
        XCTAssertEqual(events.filter { $0 == "process_started" }.count, 1)
        XCTAssertEqual(events.filter { $0 == "process_completed" }.count, 1)
    }
    @MainActor
    func testMonitorDebugClassifiesErrorsWithoutEchoingArgumentsOrOutput() async throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        let result = await run("printf 'FAKE-COMMAND-CONTENT'; printf 'Permission denied FAKE-SECRET' >&2; exit 23")
        XCTAssertEqual(result, .failure(.commandFailed(23)))
        let text = String(decoding: try RuntimeLog.shared.snapshot(), as: UTF8.self)
        XCTAssertTrue(text.contains("permission_denied"))
        XCTAssertFalse(text.contains("FAKE-COMMAND-CONTENT")); XCTAssertFalse(text.contains("FAKE-SECRET"))
        let fields = try XCTUnwrap(records().last?["fields"] as? [String: String])
        XCTAssertEqual(fields["exit_code"], "23")
    }
    @MainActor
    func testNoisyStderrIsDrainedWithoutContaminatingSample() async throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        let result = await run("i=0; while [ $i -lt 5000 ]; do printf 'FAKE-PRIVATE-NOISE-NOISE\\n' >&2; i=$((i+1)); done; printf sample")
        XCTAssertEqual(try result.get(), Data("sample".utf8))
        XCTAssertFalse(String(decoding: try RuntimeLog.shared.snapshot(), as: UTF8.self).contains("FAKE-PRIVATE"))
    }
    @MainActor
    func testMonitorTimeoutOutputLimitAndCancellationRemainBounded() async throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        let timedOut = await run("while :; do :; done", timeout: 0.1)
        XCTAssertEqual(timedOut, .failure(.timeout))
        let limited = await run("printf 123456789", maximumBytes: 4)
        XCTAssertEqual(limited, .failure(.outputLimit))
        let cancelled: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            let job = MonitorProcess(executable: "/bin/sh", arguments: ["-c", "while :; do :; done"]) {
                continuation.resume(returning: $0)
            }
            job.cancel()
        }
        XCTAssertEqual(cancelled, .failure(.cancelled))
        XCTAssertTrue(try records().contains { $0["event"] as? String == "stop_requested" })
    }
    @MainActor
    func testMissingExecutableReportsSafeLaunchError() async throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        let result: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            _ = MonitorProcess(executable: "/no-such-docklark-executable", arguments: ["FAKE-SECRET"]) {
                continuation.resume(returning: $0)
            }
        }
        XCTAssertEqual(result, .failure(.launchFailed))
        let text = String(decoding: try RuntimeLog.shared.snapshot(), as: UTF8.self)
        XCTAssertTrue(text.contains("process_launch_failed")); XCTAssertFalse(text.contains("FAKE-SECRET"))
    }
    @MainActor
    func testActualLocalLinuxSampleStillParses() async throws {
        #if os(Linux)
        let root = try startLog(.debug); defer { stopLog(root) }
        let result = await run(RemoteMetricsCommand.script)
        let sample = try RemoteMetricsSample.parse(result.get())
        XCTAssertGreaterThan(sample.cpuCount, 0); XCTAssertGreaterThan(sample.memoryTotalKiB, 0)
        #else
        throw XCTSkip("Linux /proc integration test; not a macOS remote-host test")
        #endif
    }
    @MainActor
    func testMonitorLogsOverlapStaleReplyAndEveryParsedSample() throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        var pending: [ResourceMonitor.Completion] = []
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, done in pending.append(done); return {} }
        let id = UUID(), target = try RemoteMonitorTarget(generation: id, socketPath: SSHControlPath.sessionDirectoryPath(id: id) + "/m",
                                                         host: "example.test", port: 22, username: "test")
        monitor.configure(target: target, interval: 5, enabled: true, idleReason: "")
        monitor.refreshNow(); monitor.refreshNow()
        XCTAssertEqual(pending.count, 1)
        let old = pending[0]
        monitor.stop(); old(.success(Data()))
        monitor.configure(target: target, interval: 5, enabled: true, idleReason: "")
        for _ in 0..<2 {
            monitor.refreshNow(); pending.last?(.success(Self.sample))
            XCTAssertNotNil(monitor.presentation.sample)
        }
        monitor.stop()
        let events = try records().compactMap { $0["event"] as? String }
        XCTAssertTrue(events.contains("refresh_skipped"))
        XCTAssertTrue(events.contains("sample.stale_reply_ignored"))
        XCTAssertEqual(events.filter { $0 == "sample.parsed" }.count, 2)
    }
    @MainActor
    func testMonitorLogsParseFailureWithoutRemoteSampleText() throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        var done: ResourceMonitor.Completion?
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, completion in done = completion; return {} }
        let target = try RemoteMonitorTarget(generation: UUID(), socketPath: SSHControlPath.sessionDirectoryPath() + "/m",
                                             host: "example.test", port: 22, username: "test")
        monitor.configure(target: target, interval: 5, enabled: true, idleReason: "")
        monitor.refreshNow(); done?(.success(Data("FAKE-PRIVATE-SERVER-BANNER".utf8))); monitor.stop()
        let text = String(decoding: try RuntimeLog.shared.snapshot(), as: UTF8.self)
        XCTAssertTrue(text.contains("sample_failed")); XCTAssertTrue(text.contains("parse"))
        XCTAssertFalse(text.contains("FAKE-PRIVATE-SERVER-BANNER"))
    }
    func testSFTPDebugCorrelatesFramingWithoutRecordingPathOrData() throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        let transport = try SFTPProcessTransport(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exec cat"], cancellation: SFTPCancellation(), timeout: 3)
        defer { transport.close() }
        let packet = Data([16]) + SFTPWire.uint32(42) + SFTPWire.string("/FAKE-PRIVATE-FILENAME")
        try transport.send(packet); XCTAssertEqual(try transport.receive(), packet)
        transport.close()
        let text = String(decoding: try RuntimeLog.shared.snapshot(), as: UTF8.self)
        XCTAssertTrue(text.contains("request_sending")); XCTAssertTrue(text.contains("response_received"))
        XCTAssertFalse(text.contains("FAKE-PRIVATE-FILENAME"))
        let response = try XCTUnwrap(records().first { $0["event"] as? String == "response_received" })
        XCTAssertEqual((response["fields"] as? [String: String])?["request_id"], "42")
        XCTAssertThrowsError(try transport.receive()) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
    }
    func testSFTPTimeoutAndCancellationProduceDifferentDiagnostics() throws {
        let root = try startLog(.debug); defer { stopLog(root) }
        let cancellation = SFTPCancellation()
        let transport = try SFTPProcessTransport(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "while :; do :; done"], cancellation: cancellation, timeout: 0.1)
        defer { transport.close() }
        XCTAssertThrowsError(try transport.receive()) { XCTAssertEqual($0 as? SFTPError, .timeout) }
        cancellation.cancel()
        XCTAssertThrowsError(try transport.receive()) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
        XCTAssertEqual(try records().filter { $0["event"] as? String == "process_failed" }.count, 2)
    }
    func testSFTPNumericHeadersIncludeStatusButNeverMessage() {
        let packet = Data([101]) + SFTPWire.uint32(9) + SFTPWire.uint32(3) + SFTPWire.string("FAKE-SECRET")
        let fields = SFTPWireDiagnostics.fields(packet)
        XCTAssertEqual(fields["request_id"], "9"); XCTAssertEqual(fields["sftp_status"], "3")
        XCTAssertFalse(fields.values.contains { $0.contains("FAKE-SECRET") })
        XCTAssertEqual(SFTPWireDiagnostics.fields(Data([2, 0, 0, 0, 3]))["protocol_version"], "3")
        XCTAssertEqual(SFTPWireDiagnostics.fields(Data())["packet_bytes"], "0")
    }
    private static let sample = Data("""
    DOCKLARK_METRICS_V1
    host test
    cpu 10 0 5 100 0 0 0 0
    btime 10
    cores 1
    MemTotal: 1000 kB
    MemFree: 200 kB
    Buffers: 10 kB
    Cached: 100 kB
    SwapTotal: 0 kB
    SwapFree: 0 kB
    load 0.1 0.2 0.3
    uptime 20
    DOCKLARK_METRICS_END
    """.utf8)
}
