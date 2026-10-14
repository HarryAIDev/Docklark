import Foundation
import XCTest
@testable import SessionCore

final class SSHReuseConsumerTests: XCTestCase {
    func testSFTPAndMonitoringUseTheSameReservedMasterWithoutReauthentication() throws {
        let generation = UUID(), directory = try SSHMultiplexingDirectory(generation: generation)
        defer { directory.close() }
        let channel = try SSHConnectionChannel(generation: generation, socketPath: directory.socketPath,
                                               host: "192.0.2.10", port: 22, username: "tester")
        let target = try XCTUnwrap(channel.authenticatedTarget(isConnected: true, generation: generation))
        let sftp = try SFTPEndpoint(generation: target.generation, socketPath: target.socketPath,
                                    host: target.host, port: target.port, username: target.username)
        XCTAssertEqual(channel.masterOptions, RemoteMetricsCommand.masterOptions(socketPath: directory.socketPath))
        XCTAssertTrue(channel.masterOptions.contains("ControlMaster=yes"))
        XCTAssertTrue(channel.masterOptions.contains("ControlPath=\(directory.socketPath)"))
        XCTAssertEqual(sftp.socketPath, target.socketPath)
        XCTAssertEqual(sftp.generation, target.generation)
        for arguments in [sftp.arguments, target.arguments] {
            let index = try XCTUnwrap(arguments.firstIndex(of: "-S"))
            XCTAssertEqual(arguments[index + 1], directory.socketPath)
            for option in ["ControlMaster=no", "ControlPersist=no", "ProxyCommand=/usr/bin/false",
                           "BatchMode=yes", "StrictHostKeyChecking=yes", "RequestTTY=no", "PermitLocalCommand=no"] {
                XCTAssertTrue(arguments.contains(option), option)
            }
        }
        XCTAssertEqual(sftp.arguments.last, "sftp")
        XCTAssertTrue(sftp.arguments.contains("-s"))
        XCTAssertEqual(target.arguments.last, RemoteMetricsCommand.remoteCommand)
        XCTAssertNil(channel.authenticatedTarget(isConnected: false, generation: generation))
        XCTAssertNil(channel.authenticatedTarget(isConnected: true, generation: UUID()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.socketPath))
    }

    func testGeneratedAddressDoesNotNeedBridgeURLOrTemporaryDirectory() throws {
        for _ in 0..<32 {
            let directory = try SSHMultiplexingDirectory(generation: UUID())
            defer { directory.close() }
            XCTAssertEqual(directory.socketPath.utf8.count, 48)
            XCTAssertNoThrow(try RemoteMonitorTarget(generation: directory.generation, socketPath: directory.socketPath,
                                                     host: "2001:db8::1", port: 2222, username: "root"))
            XCTAssertNoThrow(try SFTPEndpoint(generation: directory.generation, socketPath: directory.socketPath,
                                             host: "server.example", port: 22, username: "operator"))
        }
    }

    func testOldLinuxSampleWithoutMemAvailableStillProducesMetrics() throws {
        // Synthetic /proc-format fixtures, not captures from the user's Ubuntu servers.
        let first = try RemoteMetricsSample.parse(Data(sample().utf8))
        let second = try RemoteMetricsSample.parse(Data(sample(cpu: "150 0 50 900 0 0 0 0 0 0", uptime: "105.0").utf8))
        XCTAssertTrue(first.memoryIsEstimated)
        XCTAssertEqual(first.memoryUsedKiB, 640)
        XCTAssertEqual(first.memoryPercent, 62.5)
        XCTAssertEqual(first.swapUsedKiB, 0)
        XCTAssertNil(first.swapPercent)
        XCTAssertNil(first.cpuPercent(since: nil))
        XCTAssertEqual(try XCTUnwrap(second.cpuPercent(since: first)), 50, accuracy: 0.001)
    }

    func testLinuxSampleWithMemAvailableUsesKernelValue() throws {
        let text = sample().replacingOccurrences(of: "MemFree: 128 kB", with: "MemFree: 128 kB\nMemAvailable: 600 kB")
        let value = try RemoteMetricsSample.parse(Data(text.utf8))
        XCTAssertFalse(value.memoryIsEstimated)
        XCTAssertEqual(value.memoryUsedKiB, 424)
        XCTAssertEqual(value.load, [0.25, 0.5, 0.75])
        XCTAssertEqual(value.cpuCount, 2)
    }

    func testReadOnlyMetricsCommandRunsLocallyWithoutRemotePackages() throws {
        // Exercises the unchanged platform script and parser on the test runner only.
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", RemoteMetricsCommand.remoteCommand]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let value = try RemoteMetricsSample.parse(data)
        XCTAssertGreaterThan(value.memoryTotalKiB, 0)
        XCTAssertGreaterThan(value.cpuCount, 0)
        XCTAssertFalse(value.hostname.isEmpty)
        XCTAssertGreaterThanOrEqual(value.memoryPercent, 0)
        XCTAssertLessThanOrEqual(value.memoryPercent, 100)
    }

    private func sample(cpu: String = "100 0 50 850 0 0 0 0 0 0", uptime: String = "100.0") -> String {
        """
        DOCKLARK_METRICS_V1
        host linux-fixture
        cpu \(cpu)
        btime 100000
        MemTotal: 1024 kB
        MemFree: 128 kB
        Buffers: 64 kB
        Cached: 192 kB
        SReclaimable: 32 kB
        Shmem: 32 kB
        SwapTotal: 0 kB
        SwapFree: 0 kB
        load 0.25 0.5 0.75
        uptime \(uptime)
        cores 2
        DOCKLARK_METRICS_END
        """
    }
}
