import Foundation
import XCTest
@testable import SessionCore

final class AuxiliaryDiagnosticsTests: XCTestCase {
    @MainActor
    private func run(_ script: String, timeout: TimeInterval = 3, maximumBytes: Int = 65536) async -> Result<Data, ResourceMonitorError> {
        await withCheckedContinuation { continuation in
            _ = MonitorProcess(executable: "/bin/sh", arguments: ["-c", script], timeout: timeout,
                               maximumBytes: maximumBytes) { continuation.resume(returning: $0) }
        }
    }
    @MainActor
    func testMonitorDrainsNoisyStderrWithoutContaminatingStdout() async throws {
        let result = await run("i=0; while [ $i -lt 5000 ]; do printf 'diagnostic-noise-noise-noise\\n' >&2; i=$((i+1)); done; printf sample")
        XCTAssertEqual(try result.get(), Data("sample".utf8))
    }
    @MainActor
    func testMonitorPreservesExitCodeAndTimeout() async {
        let failed = await run("printf 'Permission denied' >&2; exit 23")
        XCTAssertEqual(failed, .failure(.commandFailed(23)))
        let timedOut = await run("while :; do :; done", timeout: 0.1)
        XCTAssertEqual(timedOut, .failure(.timeout))
    }
    @MainActor
    func testMonitorOutputLimitAndLaunchFailure() async {
        let limited = await run("printf 123456789", maximumBytes: 4)
        XCTAssertEqual(limited, .failure(.outputLimit))
        let failed: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            _ = MonitorProcess(executable: "/docklark-test-no-such-executable", arguments: []) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(failed, .failure(.launchFailed))
    }
    @MainActor
    func testMonitorCancellationCompletesOnce() async {
        let result: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            let job = MonitorProcess(executable: "/bin/sh", arguments: ["-c", "while :; do :; done"]) {
                continuation.resume(returning: $0)
            }
            job.cancel()
        }
        XCTAssertEqual(result, .failure(.cancelled))
    }
    @MainActor
    func testActualLocalLinuxMetricsStillParseThroughNewProcessReader() async throws {
        #if os(Linux)
        let result = await run(RemoteMetricsCommand.script)
        let sample = try RemoteMetricsSample.parse(result.get())
        XCTAssertGreaterThan(sample.memoryTotalKiB, 0); XCTAssertGreaterThan(sample.cpuCount, 0)
        #else
        throw XCTSkip("Linux /proc smoke test; macOS server collection requires separate native acceptance.")
        #endif
    }
    @MainActor
    func testMonitorParsesOldKernelSampleAndRecoversAfterFailure() throws {
        var completion: ResourceMonitor.Completion?
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, done in completion = done; return {} }
        let target = try RemoteMonitorTarget(generation: UUID(), socketPath: SSHControlPath.sessionDirectoryPath() + "/m",
                                             host: "test.invalid", port: 22, username: "test")
        monitor.configure(target: target, interval: 5, enabled: true, idleReason: "")
        monitor.refreshNow(); completion?(.failure(.commandFailed(1)))
        XCTAssertNil(monitor.presentation.sample)
        monitor.refreshNow()
        completion?(.success(Data("""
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
        """.utf8)))
        XCTAssertEqual(monitor.presentation.sample?.memoryUsedKiB, 690)
        XCTAssertEqual(monitor.presentation.sample?.memoryIsEstimated, true)
        XCTAssertFalse(monitor.presentation.isStale); monitor.stop()
    }
    func testSFTPDrainsStderrAndStillReceivesBinaryPacket() throws {
        let transport = try SFTPProcessTransport(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "i=0; while [ $i -lt 3000 ]; do printf 'noise-noise-noise\\n' >&2; i=$((i+1)); done; printf '\\000\\000\\000\\005\\002\\000\\000\\000\\003'"],
            cancellation: SFTPCancellation(), timeout: 3)
        defer { transport.close() }
        XCTAssertEqual(try transport.receive(), Data([2, 0, 0, 0, 3]))
        transport.close()
        XCTAssertThrowsError(try transport.receive()) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
    }
    func testSFTPTimeoutAndCancellationAreBounded() throws {
        let cancellation = SFTPCancellation()
        let transport = try SFTPProcessTransport(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "while :; do :; done"], cancellation: cancellation, timeout: 0.1)
        defer { transport.close() }
        XCTAssertThrowsError(try transport.receive()) { XCTAssertEqual($0 as? SFTPError, .timeout) }
        cancellation.cancel()
        XCTAssertThrowsError(try transport.receive()) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
    }
    func testSFTPProtocolErrorsNeverPersistServerPayloads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkProtocolLogTests-\(UUID())")
        try RuntimeLog.shared.start(directory: root)
        defer { RuntimeLog.shared.stop(); try? FileManager.default.removeItem(at: root) }
        let secret = "server-message-with-fake-secret"
        let response = Data([101]) + SFTPWire.uint32(1) + SFTPWire.uint32(3) + SFTPWire.string(secret) + SFTPWire.string("")
        let transport = DiagnosticTestTransport([Data([2, 0, 0, 0, 3]), response])
        let client = try SFTPClient(transport: transport); defer { client.close() }
        XCTAssertThrowsError(try client.realPath("/private-input"))
        let text = String(decoding: try RuntimeLog.shared.snapshot(), as: UTF8.self)
        XCTAssertFalse(text.contains(secret)); XCTAssertFalse(text.contains("/private-input"))
        XCTAssertTrue(text.contains("operation_failed")); XCTAssertTrue(text.contains("sftp_status"))
    }
}

private final class DiagnosticTestTransport: SFTPTransport {
    var replies: [Data]
    init(_ replies: [Data]) { self.replies = replies }
    func send(_ payload: Data) throws {}
    func receive() throws -> Data { guard !replies.isEmpty else { throw SFTPError.invalidPacket }; return replies.removeFirst() }
    func close() {}
}
