import Foundation
import XCTest
@testable import SessionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class SSHControlPathByteValidationTests: XCTestCase {
    func testFortyEightByteProductionPathPassesEveryPredicate() {
        let id = UUID(uuidString: "12345678-ABCD-4ABC-8DEF-123456789ABC")!
        let path = SSHControlPath.sessionDirectoryPath(id: id) + "/m"
        let result = SSHControlPath.validation(path)
        XCTAssertEqual(path, "/tmp/docklark-12345678ABCD4ABC8DEF123456789ABC/m")
        XCTAssertEqual(result.byteCount, 48)
        XCTAssertTrue(result.prefixMatches); XCTAssertTrue(result.directoryPresent); XCTAssertTrue(result.socketPresent)
        XCTAssertTrue(result.lengthFits); XCTAssertTrue(result.aliasFits); XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.separatorCount, 3); XCTAssertNil(result.invalidByteOffset)
        XCTAssertEqual(result.fields["validation_ok"], "true")
        XCTAssertEqual(result.fields["validator"], "ascii-v2")
    }
    func testBridgedAndDynamicallyConstructedStringsUseSameBytePolicy() {
        let literal = "/tmp/docklark-12345678ABCD4ABC8DEF123456789ABC/m"
        let bridged = (literal as NSString) as String
        let joined = ["", "tmp", "docklark-12345678ABCD4ABC8DEF123456789ABC", "m"].joined(separator: "/")
        for path in [literal, bridged, joined, String(decoding: literal.utf8, as: UTF8.self)] {
            XCTAssertTrue(SSHControlPath.isSafeForMultiplexing(path))
        }
    }
    func testBoundaryAndAliasBudgetRemainSeparate() {
        let prefix = "/tmp/docklark-test/"
        for length in [78, 79, 86, 87] {
            let result = SSHControlPath.validation(prefix + String(repeating: "x", count: length - prefix.utf8.count))
            XCTAssertEqual(result.isValid, length <= 86)
            XCTAssertEqual(result.aliasFits, length <= 78)
        }
    }
    func testUnsafeShapesStillFailClosed() {
        let paths = ["", "/tmp/docklark-", "/tmp/docklark-/m", "/tmp/docklark-a", "/tmp/docklark-a/",
            "tmp/docklark-a/m", "/private/tmp/docklark-a/m", "/tmp/not-docklark/m", "/tmp/docklark-a//m",
            "/tmp/docklark-a/m/", "/tmp/docklark-a/sub/m", "/tmp/docklark-a/../m", "/tmp/docklark-a/%C",
            "/tmp/docklark-a/${HOME}", "/tmp/docklark-a/a b", "/tmp/docklark-a/a\nb", "/tmp/docklark-a/a\0b",
            "/tmp/docklark-a/中文", "/tmp/docklark-a/m😀", "/tmp/docklark-" + String(repeating: "a", count: 100) + "/m"]
        for path in paths {
            XCTAssertFalse(SSHControlPath.isSafeForMultiplexing(path), path.debugDescription)
            XCTAssertTrue(RemoteMetricsCommand.masterOptions(socketPath: path).contains("ControlPath=none"))
            XCTAssertThrowsError(try SFTPEndpoint(generation: UUID(), socketPath: path, host: "example.test", port: 22, username: "test"))
        }
    }
    func testEveryByteIsCheckedAgainstTheExplicitAlphabet() {
        for value in 0...255 {
            let byte = UInt8(value)
            let allowed = byte == 45 || (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            let path = "/tmp/docklark-test/" + String(decoding: [byte], as: UTF8.self)
            XCTAssertEqual(SSHControlPath.isSafeForMultiplexing(path), allowed, "byte \(value)")
        }
    }
    func testFailedPredicateDiagnosticsAreSpecific() {
        let whitespace = SSHControlPath.validation("/tmp/docklark-a/m ")
        XCTAssertEqual(whitespace.invalidByte, 32)
        XCTAssertEqual(whitespace.fields["ascii_ok"], "false")
        XCTAssertEqual(whitespace.fields["invalid_byte_hex"], "20")
        XCTAssertEqual(SSHControlPath.validation("/tmp/docklark-a/sub/m").fields["separator_count"], "4")
        XCTAssertFalse(SSHControlPath.validation("/tmp/docklark-/m").directoryPresent)
        XCTAssertFalse(SSHControlPath.validation("/tmp/docklark-a/").socketPresent)
    }
    func testThousandGenerationsRemainUniqueWithoutTruncatingUUID() {
        let paths = (0..<1000).map { _ in SSHControlPath.sessionDirectoryPath() + "/m" }
        XCTAssertEqual(Set(paths).count, 1000)
        XCTAssertTrue(paths.allSatisfy { $0.utf8.count == 48 && SSHControlPath.validation($0).aliasFits && SSHControlPath.isSafeForMultiplexing($0) })
    }
    func testSocketStatesAndExclusiveDirectoryOwnership() throws {
        let generation = UUID(), path = SSHControlPath.sessionDirectoryPath(id: generation) + "/m"
        XCTAssertEqual(SSHControlSocket.inspect(path).code, "directory_missing")
        let directory = try SSHMultiplexingDirectory(generation: generation); defer { directory.close() }
        XCTAssertThrowsError(try SSHMultiplexingDirectory(generation: generation))
        let status = SSHControlSocket.inspect(path)
        XCTAssertEqual(status.code, "socket_missing")
        XCTAssertEqual(status.fields["validation_ok"], "true")
        try Data().write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(SSHControlSocket.inspect(path).code, "unsafe_socket")
        XCTAssertEqual(chmod(directory.directoryPath, 0o755), 0)
        XCTAssertEqual(SSHControlSocket.inspect(path).code, "unsafe_directory")
        XCTAssertEqual(chmod(directory.directoryPath, 0o700), 0)
    }
    func testRealUnixSocketBindingFitsWithOpenSSHRandomSuffix() throws {
        let directory = try SSHMultiplexingDirectory(generation: UUID()); defer { directory.close() }
        let temporary = directory.socketPath + ".0123456789abcdef"
        #if canImport(Darwin)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        XCTAssertGreaterThanOrEqual(fd, 0); defer { sftpCloseDescriptor(fd); _ = unlink(temporary) }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let bytes = Array(temporary.utf8) + [0]
        XCTAssertLessThanOrEqual(bytes.count + SSHControlPath.aliasReserveBytes, 104)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(link(temporary, directory.socketPath), 0)
        XCTAssertEqual(unlink(temporary), 0)
        XCTAssertTrue(SSHControlSocket.inspect(directory.socketPath).isReady)
        try SSHControlSocket.requireReady(directory.socketPath, category: "test")
    }
    func testBothConsumersReuseTheSameSafeSocketAndFailClosed() throws {
        let id = UUID(), path = SSHControlPath.sessionDirectoryPath(id: id) + "/m"
        let sftp = try SFTPEndpoint(generation: id, socketPath: path, host: "example.test", port: 22, username: "test")
        let monitor = try RemoteMonitorTarget(generation: id, socketPath: path, host: "example.test", port: 22, username: "test")
        for args in [sftp.arguments, monitor.arguments] {
            let index = try XCTUnwrap(args.firstIndex(of: "-S"))
            XCTAssertEqual(args[index + 1], path)
            XCTAssertTrue(args.contains("ProxyCommand=/usr/bin/false"))
            XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        }
        XCTAssertThrowsError(try SFTPProcessTransport(endpoint: sftp, cancellation: SFTPCancellation())) {
            XCTAssertTrue($0 is SSHControlSocketError)
        }
    }
    func testSystemSSHAcceptsProductionOptionsWithoutNetwork() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else { throw XCTSkip("OpenSSH unavailable") }
        let path = SSHControlPath.sessionDirectoryPath() + "/m", process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "-F", "/dev/null", "-T"] + RemoteMetricsCommand.masterOptions(socketPath: path) + ["--", "example.test"]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(text.contains("controlpath " + path))
        XCTAssertTrue(text.contains("controlmaster true") || text.contains("controlmaster yes"))
    }
}
