import Foundation
import XCTest
@testable import SessionCore

final class SSHEntryValidationTests: XCTestCase {
    private let generation = UUID(uuidString: "AABBCCDD-1122-3344-5566-778899001122")!
    private var path: String { SSHControlPath.sessionDirectoryPath(id: generation) + "/m" }
    private func validation(host: String = "192.0.2.42", port: Int = 22, user: String = "ops", socket: String? = nil) -> SSHEntryValidation {
        SSHEntryValidation(socketPath: socket ?? path, host: host, port: port, username: user)
    }
    private func assertConsumersReject(host: String = "192.0.2.42", port: Int = 22, user: String = "ops", socket: String? = nil,
                                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try RemoteMonitorTarget(generation: generation, socketPath: socket ?? path,
            host: host, port: port, username: user), file: file, line: line) {
            XCTAssertEqual($0 as? ResourceMonitorError, .invalidTarget, file: file, line: line)
        }
        XCTAssertThrowsError(try SFTPEndpoint(generation: generation, socketPath: socket ?? path,
            host: host, port: port, username: user), file: file, line: line) {
            XCTAssertEqual($0 as? SFTPError, .invalidTarget, file: file, line: line)
        }
    }
    func testPrimaryIPv4ConfigurationCreatesChannelMonitorAndSFTP() throws {
        // Documentation addresses: same input shapes as the report, not users' private hosts.
        for (host, user) in [("192.0.2.42", "opsuser"), ("198.51.100.249", "root")] {
            let login = try SSHLaunchConfiguration(host: host, port: "22", username: user, authentication: .password)
            let channel = try SSHConnectionChannel(generation: generation, socketPath: path,
                host: login.host, port: login.port, username: login.username)
            let target = try XCTUnwrap(channel.authenticatedTarget(isConnected: true, generation: generation))
            let sftp = try SFTPEndpoint(generation: target.generation, socketPath: target.socketPath,
                host: target.host, port: target.port, username: target.username)
            XCTAssertEqual(sftp.host, host); XCTAssertEqual(sftp.username, user)
            XCTAssertEqual(sftp.socketPath, target.socketPath); XCTAssertEqual(sftp.port, login.port)
            XCTAssertTrue(channel.masterOptions.contains("ControlMaster=yes"))
        }
    }
    func testDNSIPv6AndUnicodeLoginNamesAreNotRewritten() throws {
        for host in ["build-node.example.test", "node_under.example", "::1", "2001:db8::42", "fe80::1%en0"] {
            for user in ["ops-user", "user.name", "svc$", "DOMAIN\\user", "用户", "café"] {
                let login = try SSHLaunchConfiguration(host: host, port: "2222", username: user)
                let channel = try SSHConnectionChannel(generation: generation, socketPath: path,
                    host: login.host, port: login.port, username: login.username)
                let endpoint = try SFTPEndpoint(generation: generation, socketPath: path, host: host, port: 2222, username: user)
                XCTAssertEqual(channel.target.host, host); XCTAssertEqual(endpoint.username, user)
            }
        }
    }
    func testEveryASCIIHostCharacterMatchesTheExplicitAllowList() throws {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:%".utf8)
        for byte in UInt8(0)...UInt8(127) {
            let host = "a" + String(UnicodeScalar(byte)) + "b"
            XCTAssertEqual(validation(host: host).isValid, allowed.contains(byte), "ASCII \(byte)")
            if allowed.contains(byte) {
                XCTAssertNoThrow(try SFTPEndpoint(generation: generation, socketPath: path, host: host, port: 22, username: "root"))
                XCTAssertNoThrow(try RemoteMonitorTarget(generation: generation, socketPath: path, host: host, port: 22, username: "root"))
            } else { assertConsumersReject(host: host) }
        }
    }
    func testInvalidHostShapesAndOptionInjectionRemainRejected() {
        for host in ["", "-oProxyCommand=x", "host name", "ssh://example.test", "[::1]", "主机", "node\nnext", "node\0next"] {
            XCTAssertFalse(validation(host: host).isValid); assertConsumersReject(host: host)
        }
    }
    func testHostLengthBoundaryIsMeasuredInBytes() {
        XCTAssertTrue(validation(host: String(repeating: "a", count: 253)).isValid)
        let long = String(repeating: "a", count: 254)
        XCTAssertEqual(validation(host: long).failures, ["host_length"]); assertConsumersReject(host: long)
    }
    func testPortBoundsCannotOverflowAndBothConsumersAgree() {
        for port in [1, 22, 2222, 65535] { XCTAssertTrue(validation(port: port).isValid) }
        for port in [Int.min, -1, 0, 65536, Int.max] {
            XCTAssertEqual(validation(port: port).failures, ["port_range"]); assertConsumersReject(port: port)
        }
    }
    func testASCIIUserControlsAndWhitespaceRemainRejected() {
        for scalar in Array(0...32) + [127] {
            let user = "ops" + String(UnicodeScalar(scalar)!) + "user"
            XCTAssertEqual(validation(user: user).failures, ["user_character"])
            assertConsumersReject(user: user)
        }
        for user in ["", "-root"] { XCTAssertFalse(validation(user: user).isValid); assertConsumersReject(user: user) }
    }
    func testUnicodeWhitespaceAndFormatControlsRemainRejected() {
        for scalar in [0x85, 0xA0, 0x61C, 0x1680, 0x2000, 0x200B, 0x200F, 0x2028, 0x202E, 0x2060, 0x3000, 0xFEFF, 0xE0001] {
            let user = "ops" + String(UnicodeScalar(scalar)!)
            XCTAssertEqual(validation(user: user).failures, ["user_character"], "U+\(String(scalar, radix: 16))")
            assertConsumersReject(user: user)
        }
    }
    func testUserLengthBoundaryUsesUTF8NotCharacterCount() {
        XCTAssertTrue(validation(user: String(repeating: "é", count: 128)).isValid)
        let user = String(repeating: "é", count: 129)
        XCTAssertEqual(validation(user: user).userByteCount, 258)
        XCTAssertEqual(validation(user: user).failures, ["user_length"]); assertConsumersReject(user: user)
    }
    func testUnsafeSocketStillHasDistinctChannelError() {
        let socket = "/tmp/unowned/m"
        XCTAssertEqual(validation(socket: socket).failures, ["control_path"])
        assertConsumersReject(socket: socket)
        XCTAssertThrowsError(try SSHConnectionChannel(generation: generation, socketPath: socket,
            host: "192.0.2.42", port: 22, username: "ops")) {
            XCTAssertEqual($0 as? SSHConnectionChannelError, .invalidControlPath)
        }
    }
    func testNewGenerationsRemainIsolatedAndRequireAuthentication() throws {
        let first = try SSHConnectionChannel(generation: generation, socketPath: path, host: "192.0.2.42", port: 22, username: "root")
        XCTAssertNil(first.authenticatedTarget(isConnected: false, generation: generation))
        XCTAssertNil(first.authenticatedTarget(isConnected: true, generation: UUID()))
        let nextID = UUID(), nextPath = SSHControlPath.sessionDirectoryPath(id: nextID) + "/m"
        let next = try SSHConnectionChannel(generation: nextID, socketPath: nextPath, host: "192.0.2.42", port: 22, username: "root")
        XCTAssertNotEqual(first.target.socketPath, next.target.socketPath)
    }
    func testAuxiliaryArgumentsKeepExactTargetAndFailClosed() throws {
        let monitor = try RemoteMonitorTarget(generation: generation, socketPath: path, host: "192.0.2.42", port: 2222, username: "ops")
        let sftp = try SFTPEndpoint(generation: generation, socketPath: path, host: monitor.host, port: monitor.port, username: monitor.username)
        for args in [monitor.arguments, sftp.arguments] {
            XCTAssertEqual(Array(args.prefix(2)), ["-F", "/dev/null"])
            for option in ["ProxyCommand=/usr/bin/false", "BatchMode=yes", "StrictHostKeyChecking=yes", "ControlMaster=no", "ForwardAgent=no", "ForwardX11=no", "PermitLocalCommand=no"] {
                XCTAssertTrue(args.contains(option), option)
            }
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "-S")) + 1], path)
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "-p")) + 1], "2222")
            XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--")) + 1], monitor.host)
        }
    }
    func testFailuresIdentifyEveryInvalidPredicateWithoutRecordingValues() {
        let value = validation(host: "-private host", port: 0, user: "-private\nuser", socket: "/unowned")
        XCTAssertEqual(value.failures, ["control_path", "host_option_prefix", "host_character", "port_range", "user_option_prefix", "user_character"])
        let text = value.fields.description
        XCTAssertFalse(text.contains("private")); XCTAssertFalse(text.contains("/unowned"))
        XCTAssertEqual(value.fields["host_invalid_byte_offset"], "8")
        XCTAssertEqual(value.fields["user_invalid_scalar_offset"], "8")
    }
    func testINFOFailuresAndDEBUGSuccessKeepPredicatesAfterRedaction() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkEndpointTests-\(UUID())")
        let logger = RuntimeLog(); try logger.start(directory: directory)
        defer { logger.stop(); try? FileManager.default.removeItem(at: directory) }
        validation().record(consumer: .monitor, generation: generation, logger: logger)
        validation(user: "invalid\nlogin").record(consumer: .sftp, generation: generation, logger: logger)
        var text = String(decoding: try logger.snapshot(), as: UTF8.self)
        XCTAssertTrue(text.contains("endpoint_validation_failed")); XCTAssertFalse(text.contains("endpoint_validated"))
        logger.setVerbosity(.debug)
        validation().record(consumer: .monitor, generation: generation, logger: logger)
        text = String(decoding: try logger.snapshot(), as: UTF8.self)
        XCTAssertTrue(text.contains("endpoint_validated")); XCTAssertFalse(text.contains("invalid\\nlogin"))
        XCTAssertTrue(text.contains("user_characters_ok\":\"false"))
        XCTAssertTrue(text.contains("user_characters_ok\":\"true"))
        XCTAssertFalse(text.contains("<redacted>"))
    }
    func testThousandGeneratedEntriesCanCreateBothConsumers() throws {
        for _ in 0..<1000 {
            let id = UUID(), path = SSHControlPath.sessionDirectoryPath(id: id) + "/m"
            let channel = try SSHConnectionChannel(generation: id, socketPath: path, host: "192.0.2.42", port: 22, username: "root")
            let sftp = try SFTPEndpoint(generation: id, socketPath: path, host: channel.target.host, port: channel.target.port, username: channel.target.username)
            XCTAssertEqual(sftp.generation, id)
        }
    }
    func testActualLocalLinuxMetricsScriptStillParses() throws {
        #if os(Linux)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", RemoteMetricsCommand.script]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let sample = try RemoteMetricsSample.parse(data)
        XCTAssertGreaterThan(sample.memoryTotalKiB, 0); XCTAssertGreaterThan(sample.cpuCount, 0)
        #else
        throw XCTSkip("This test reads Linux /proc; native macOS remote sampling is a separate acceptance test.")
        #endif
    }
    private func linuxSample(host: String = "test-node") -> Data {
        Data("""
        DOCKLARK_METRICS_V1
        host \(host)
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
    func testOldKernelMetricsAndHostControlChecks() throws {
        let sample = try RemoteMetricsSample.parse(linuxSample())
        XCTAssertTrue(sample.memoryIsEstimated); XCTAssertEqual(sample.memoryUsedKiB, 690)
        for host in ["bad\0host", "bad\u{200E}host"] { XCTAssertThrowsError(try RemoteMetricsSample.parse(linuxSample(host: host))) }
    }
    func testDarwinMetricsAndHostControlChecks() throws {
        func sample(_ host: String) -> Data { Data("""
        DOCKLARK_METRICS_DARWIN_V1
        host \(host)
        btime 10
        cores 4
        uptime 20
        cpuPercent 25.0
        memoryTotalKiB 1000
        memoryUsedKiB 600
        swapTotalKiB 0
        swapUsedKiB 0
        load 0.1 0.2 0.3
        DOCKLARK_METRICS_END
        """.utf8) }
        XCTAssertEqual(try RemoteMetricsSample.parse(sample("test-mac")).sampledCPUPercent, 25)
        XCTAssertThrowsError(try RemoteMetricsSample.parse(sample("bad\u{200E}host")))
    }
}
