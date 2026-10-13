import Foundation
import XCTest
@testable import SessionCore

@MainActor
final class MonitorProcessTests: XCTestCase {
    private func run(_ script: String, timeout: Double = 2, limit: Int = 65536) async -> Result<Data, ResourceMonitorError> {
        await withCheckedContinuation { continuation in
            _ = MonitorProcess(executable: "/bin/sh", arguments: ["-c", script], timeout: timeout, maximumBytes: limit) {
                continuation.resume(returning: $0)
            }
        }
    }
    func testBoundedProcessCollectsCompleteOutput() async throws {
        let data = try await run("printf 'hello\\n'; printf 'world\\n'").get()
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "hello\nworld\n")
    }
    func testReadOnlyCollectorRunsAgainstRealLinuxProc() async throws {
        #if os(Linux)
        let data = try await run(RemoteMetricsCommand.remoteCommand).get()
        let sample = try RemoteMetricsSample.parse(data)
        XCTAssertGreaterThan(sample.memoryTotalKiB, 0); XCTAssertGreaterThan(sample.cpuCount, 0)
        XCTAssertFalse(sample.hostname.isEmpty)
        #else
        throw XCTSkip("真实 /proc 采集用例仅适用于 Linux；macOS 是客户端，不是本次采集目标。")
        #endif
    }
    func testExitFailureDoesNotBecomeAValidSnapshot() async throws {
        let result = await run("printf 'partial'; exit 65")
        XCTAssertEqual(result, .failure(.commandFailed(65)))
    }
    func testOutputLimitStopsNoisyChild() async throws {
        let result = await run("i=0; while [ $i -lt 10000 ]; do printf '0123456789'; i=$((i+1)); done", limit: 512)
        XCTAssertEqual(result, .failure(.outputLimit))
    }
    func testTimeoutKillsUnresponsiveChildWithoutBlockingMainActor() async throws {
        let began = Date()
        let result = await run("trap '' TERM; while :; do :; done", timeout: 0.1)
        XCTAssertEqual(result, .failure(.timeout)); XCTAssertLessThan(Date().timeIntervalSince(began), 2)
    }
    func testCancellationReturnsOnceAndReapsChild() async throws {
        let result: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            let job = MonitorProcess(executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"], timeout: 2) {
                continuation.resume(returning: $0)
            }
            job.cancel(); job.cancel()
        }
        XCTAssertEqual(result, .failure(.cancelled))
    }
    func testMissingMultiplexSocketFailsClosedWithSystemSSH() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else {
            throw XCTSkip("当前环境缺少系统 OpenSSH，无法运行连接复用集成测试。")
        }
        let target = try RemoteMonitorTarget(generation: UUID(),
            socketPath: "/tmp/docklark-\(UUID().uuidString)/m-test", host: "127.0.0.1", port: 9, username: "test")
        let result: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            _ = MonitorProcess(executable: "/usr/bin/ssh", arguments: target.arguments, timeout: 2) {
                continuation.resume(returning: $0)
            }
        }
        XCTAssertEqual(result, .failure(.commandFailed(255)))
    }
    func testMissingExecutableReturnsAnAsyncFailure() async throws {
        let result: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            _ = MonitorProcess(executable: "/nonexistent/docklark-test", arguments: []) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(result, .failure(.launchFailed))
    }
}
