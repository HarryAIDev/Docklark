import Foundation
import XCTest
@testable import SessionCore

final class AuxiliaryChannelRegressionTests: XCTestCase {
    private let generation = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private func path(_ generation: UUID) throws -> String {
        try SSHConnectionChannel.socketPath(directoryPath: SSHControlPath.sessionDirectoryPath(id: generation), generation: generation)
    }
    func testLiteralDirectoryMatchesURLWithoutDependingOnFilesystem() {
        let literal = SSHControlPath.sessionDirectoryPath(id: generation)
        XCTAssertEqual(literal, "/tmp/docklark-0123456789ABCDEF0123456789ABCDEF")
        XCTAssertEqual(SSHControlPath.sessionDirectory(id: generation).path, literal)
    }
    func testRawAndPrivateAliasResolveToSameReservedAddress() throws {
        let literal = SSHControlPath.sessionDirectoryPath(id: generation)
        let expected = try path(generation)
        for parent in [literal, literal + "/", "/private" + literal, "/private" + literal + "/"] {
            XCTAssertEqual(try SSHConnectionChannel.socketPath(directoryPath: parent, generation: generation), expected)
        }
    }
    func testCanonicalAliasAndOpenSSHBindSuffixFitDarwinLimit() throws {
        let socket = try path(generation)
        XCTAssertEqual(socket.utf8.count, 75)
        XCTAssertLessThanOrEqual(("/private" + socket + ".0123456789ABCDEF").utf8.count + 1, 104)
        XCTAssertTrue(RemoteMetricsCommand.masterOptions(socketPath: socket).contains("ControlMaster=yes"))
    }
    func testBase32PreservesEveryBitIncludingLastTwoBits() {
        var tokens = Set([SSHConnectionChannel.generationToken(UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))])
        for bit in 0..<128 {
            var bytes = [UInt8](repeating: 0, count: 16); bytes[bit / 8] = 1 << (bit % 8)
            let hex = bytes.map { String(format: "%02X", $0) }.joined()
            let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
                String(Array(hex)[range])
            }
            let token = SSHConnectionChannel.generationToken(UUID(uuidString: groups.joined(separator: "-"))!)
            XCTAssertEqual(token.count, 26); XCTAssertTrue(tokens.insert(token).inserted)
        }
        XCTAssertEqual(tokens.count, 129)
        XCTAssertEqual(SSHConnectionChannel.generationToken(generation), "AERUKZ4JVPG66AJDIVTYTK6N54")
    }
    func testUnsafeLiteralDirectoriesRemainRejected() {
        for value in ["/tmp/docklark-a/../b", "/tmp/docklark-a%h", "/tmp/docklark-a\n", "/var/tmp/docklark-a",
                      "/tmp/docklark-a/child", "relative", "/private/private/tmp/docklark-a", "/tmp/docklark-"] {
            XCTAssertThrowsError(try SSHConnectionChannel.socketPath(directoryPath: value, generation: generation), value)
        }
    }
    func testMetadataPreparationDoesNotCreateFilesOrSockets() throws {
        let id = UUID(), directory = SSHControlPath.sessionDirectory(id: UUID())
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let channel = try SSHConnectionChannel(directory: directory, generation: id, host: "127.0.0.1", port: 22, username: "ops")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: channel.target.socketPath))
    }
    func testMetadataFailureDoesNotDisableReservedMainConnection() throws {
        let socket = try path(generation)
        let masterOptions = RemoteMetricsCommand.masterOptions(socketPath: socket)
        XCTAssertThrowsError(try SSHConnectionChannel(generation: generation, socketPath: socket, host: "", port: 22, username: "ops")) {
            XCTAssertEqual($0 as? SSHConnectionChannelError, .invalidEndpoint)
        }
        let retry = try SSHConnectionChannel(generation: generation, socketPath: socket, host: "127.0.0.1", port: 22, username: "ops")
        XCTAssertEqual(retry.masterOptions, masterOptions)
        XCTAssertTrue(masterOptions.contains("ControlMaster=yes"))
    }
    func testSFTPAndMonitorUseSameReservedSocketButDifferentRemoteChannels() throws {
        let socket = try path(generation)
        let channel = try SSHConnectionChannel(generation: generation, socketPath: socket, host: "127.0.0.1", port: 2222, username: "ops")
        let target = channel.target
        let sftp = try SFTPEndpoint(generation: target.generation, socketPath: target.socketPath,
                                   host: target.host, port: target.port, username: target.username)
        XCTAssertEqual(sftp.socketPath, socket)
        for args in [target.arguments, sftp.arguments] {
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "-S")) + 1], socket)
            for option in ["ProxyCommand=/usr/bin/false", "BatchMode=yes", "StrictHostKeyChecking=yes", "ControlMaster=no", "ClearAllForwardings=yes"] {
                XCTAssertTrue(args.contains(option), option)
            }
        }
        XCTAssertTrue(sftp.arguments.contains("-s")); XCTAssertEqual(sftp.arguments.last, "sftp")
        XCTAssertEqual(target.arguments.last, RemoteMetricsCommand.remoteCommand)
        XCTAssertFalse(target.arguments.contains("-s"))
    }
    func testReconnectCannotAuthenticateOldGeneration() throws {
        let old = try SSHConnectionChannel(generation: generation, socketPath: path(generation), host: "127.0.0.1", port: 22, username: "ops")
        let next = UUID()
        XCTAssertNotEqual(try path(next), old.target.socketPath)
        XCTAssertNil(old.authenticatedTarget(isConnected: true, generation: next))
        XCTAssertNil(old.authenticatedTarget(isConnected: false, generation: generation))
    }
    func testLocalPathErrorIsNotMisreportedAsInvalidMonitorTarget() {
        XCTAssertThrowsError(try SSHConnectionChannel(generation: generation, socketPath: "/bad", host: "127.0.0.1", port: 22, username: "ops")) {
            XCTAssertEqual($0 as? SSHConnectionChannelError, .invalidControlPath)
            XCTAssertTrue($0.localizedDescription == SSHConnectionChannelError.invalidControlPath.localizedDescription)
        }
    }
    func testLegacyLinuxMemoryAndCPUBaselineRemainSupported() throws {
        let first = """
        DOCKLARK_METRICS_V1
        host old-linux
        cpu 10 0 10 80 0 0 0 0
        btime 1
        MemTotal: 1000 kB
        MemFree: 200 kB
        Buffers: 50 kB
        Cached: 100 kB
        SwapTotal: 0 kB
        SwapFree: 0 kB
        load 0.1 0.2 0.3
        uptime 100
        cores 2
        DOCKLARK_METRICS_END
        """
        let baseline = try RemoteMetricsSample.parse(Data(first.utf8))
        let next = try RemoteMetricsSample.parse(Data(first.replacingOccurrences(of: "cpu 10 0 10 80", with: "cpu 20 0 20 160").replacingOccurrences(of: "uptime 100", with: "uptime 105").utf8))
        XCTAssertTrue(baseline.memoryIsEstimated); XCTAssertEqual(baseline.memoryUsedKiB, 650)
        XCTAssertNil(baseline.cpuPercent(since: nil)); XCTAssertEqual(try XCTUnwrap(next.cpuPercent(since: baseline)), 20, accuracy: 0.001)
    }
    #if os(Linux)
    func testLinuxCollectorWithRealLocalProcData() throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", RemoteMetricsCommand.script]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let sample = try RemoteMetricsSample.parse(bytes)
        XCTAssertEqual(sample.platform, .linux); XCTAssertGreaterThan(sample.cpuCount, 0)
        XCTAssertGreaterThan(sample.memoryTotalKiB, 0); XCTAssertLessThanOrEqual(sample.memoryUsedKiB, sample.memoryTotalKiB)
    }
    #endif
}
