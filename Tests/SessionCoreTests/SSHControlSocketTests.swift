import Foundation
import XCTest
@testable import SessionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class SSHControlSocketTests: XCTestCase {
    func testCurrentAllocationFitsDarwinIncludingAliasAndOpenSSHSuffix() throws {
        for _ in 0..<1000 {
            let path = SSHControlPath.sessionDirectoryPath() + "/m"
            XCTAssertEqual(path.utf8.count, 48)
            XCTAssertTrue(SSHControlPath.isSafeForMultiplexing(path))
            XCTAssertLessThanOrEqual(path.utf8.count + 8 + 17 + 1, 104)
        }
    }
    func testMissingDirectoryAndMissingSocketAreDifferentFailures() throws {
        let id = UUID(), path = SSHControlPath.sessionDirectoryPath(id: id) + "/m"
        XCTAssertEqual(SSHControlSocket.inspect(path).code, "directory_missing")
        let directory = try SSHMultiplexingDirectory(generation: id); defer { directory.close() }
        XCTAssertEqual(SSHControlSocket.inspect(path).code, "socket_missing")
        XCTAssertThrowsError(try SSHControlSocket.requireReady(path, category: "test"))
    }
    func testLiveSocketIsRecognizedWithoutNetworkOrAuthentication() throws {
        let directory = try SSHMultiplexingDirectory(generation: UUID()); defer { directory.close() }
        #if canImport(Darwin)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        XCTAssertGreaterThanOrEqual(fd, 0); defer { sftpCloseDescriptor(fd) }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let bytes = Array(directory.socketPath.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        XCTAssertEqual(result, 0)
        XCTAssertTrue(SSHControlSocket.inspect(directory.socketPath).isReady)
        try SSHControlSocket.requireReady(directory.socketPath, category: "test")
    }
    func testUnsafeSocketAndParentPermissionsAreRejected() throws {
        let directory = try SSHMultiplexingDirectory(generation: UUID()); defer { directory.close() }
        let file = URL(fileURLWithPath: directory.socketPath)
        try Data().write(to: file)
        XCTAssertEqual(SSHControlSocket.inspect(directory.socketPath).code, "unsafe_socket")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: URL(fileURLWithPath: "/dev/null"))
        XCTAssertEqual(SSHControlSocket.inspect(directory.socketPath).code, "unsafe_socket")
        XCTAssertEqual(chmod(directory.directoryPath, 0o755), 0)
        XCTAssertEqual(SSHControlSocket.inspect(directory.socketPath).code, "unsafe_directory")
        XCTAssertEqual(chmod(directory.directoryPath, 0o700), 0)
    }
    func testGenerationsAreExclusiveAndCleanupIsIsolated() throws {
        let id = UUID(), first = try SSHMultiplexingDirectory(generation: id)
        defer { first.close() }
        XCTAssertThrowsError(try SSHMultiplexingDirectory(generation: id))
        let second = try SSHMultiplexingDirectory(generation: UUID()); defer { second.close() }
        first.close(); first.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.directoryPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.directoryPath))
    }
    func testInvalidPathCannotTriggerAnAuxiliaryConnection() throws {
        XCTAssertEqual(SSHControlSocket.inspect("/tmp/not-owned/socket").code, "invalid_path")
        let id = UUID(), path = SSHControlPath.sessionDirectoryPath(id: id) + "/m"
        let endpoint = try SFTPEndpoint(generation: id, socketPath: path, host: "test.invalid", port: 22, username: "test")
        XCTAssertThrowsError(try SFTPProcessTransport(endpoint: endpoint, cancellation: SFTPCancellation())) {
            XCTAssertTrue($0 is SSHControlSocketError)
        }
        XCTAssertTrue(endpoint.arguments.contains("ProxyCommand=/usr/bin/false"))
    }
}
