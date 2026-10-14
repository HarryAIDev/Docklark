import Foundation
import XCTest
@testable import SessionCore

final class SSHConnectionChannelTests: XCTestCase {
    private let generation = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private let directory = URL(fileURLWithPath: "/tmp/docklark-0123456789ABCDEF0123456789ABCDEF")
    func testProductionPathIsShortAndPreservesAllUUIDBits() throws {
        let path = try SSHConnectionChannel.socketPath(directory: directory, generation: generation)
        XCTAssertEqual(path, directory.path + "/m-0123456789ABCDEF0123456789ABCDEF")
        XCTAssertEqual(path.utf8.count, 81)
        XCTAssertLessThanOrEqual(path.utf8.count + 17 + 1, 104)
        XCTAssertTrue(SSHControlPath.isSafeForMultiplexing(path))
    }
    func testDarwinPrivateAliasUsesSameShortSocketName() throws {
        let canonical = URL(fileURLWithPath: "/private" + directory.path)
        XCTAssertEqual(try SSHConnectionChannel.socketPath(directory: canonical, generation: generation),
                       try SSHConnectionChannel.socketPath(directory: directory, generation: generation))
    }
    func testOnlyExpectedPrivateDirectoryShapeIsAccepted() {
        let values = ["/var/tmp/docklark-test", "/tmp/unrelated", "/tmp/docklark-test/child", "/tmp/docklark-",
                      "/tmp/docklark-bad name", "/tmp/docklark-" + String(repeating: "x", count: 200)]
        for value in values {
            XCTAssertThrowsError(try SSHConnectionChannel.socketPath(directory: URL(fileURLWithPath: value), generation: generation), value)
        }
        XCTAssertThrowsError(try SSHConnectionChannel.socketPath(directory: URL(string: "https://example.invalid/tmp/docklark-test")!, generation: generation))
    }
    func testAuthenticatedGenerationIsRequired() throws {
        let channel = try SSHConnectionChannel(directory: directory, generation: generation, host: "127.0.0.1", port: 22, username: "ops")
        XCTAssertNil(channel.authenticatedTarget(isConnected: false, generation: generation))
        XCTAssertNil(channel.authenticatedTarget(isConnected: true, generation: UUID()))
        XCTAssertEqual(channel.authenticatedTarget(isConnected: true, generation: generation), channel.target)
    }
    func testEachTabAndReconnectUseDistinctSockets() throws {
        let first = try SSHConnectionChannel.socketPath(directory: directory, generation: generation)
        XCTAssertNotEqual(first, try SSHConnectionChannel.socketPath(directory: directory, generation: UUID()))
        XCTAssertNotEqual(first, try SSHConnectionChannel.socketPath(directory: SSHControlPath.sessionDirectory(), generation: generation))
        var paths = Set<String>()
        for _ in 0..<100 { paths.insert(try SSHConnectionChannel.socketPath(directory: directory, generation: UUID())) }
        XCTAssertEqual(paths.count, 100)
    }
    func testEndpointParametersRemainSeparateAndFailClosed() throws {
        let channel = try SSHConnectionChannel(directory: directory, generation: generation, host: "2001:db8::1", port: 2222, username: "ops")
        let args = channel.target.arguments
        XCTAssertTrue(args.contains("ProxyCommand=/usr/bin/false"))
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(args.contains("BatchMode=yes"))
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "-S")) + 1], channel.target.socketPath)
        XCTAssertTrue(channel.masterOptions.contains("ControlPath=\(channel.target.socketPath)"))
        XCTAssertTrue(channel.masterOptions.contains("ControlMaster=yes"))
        XCTAssertTrue(channel.masterOptions.contains("ControlPersist=no"))
    }
    func testInvalidEndpointNeverBuildsAChannel() {
        for host in ["-bad", "x; touch /tmp/never", "name with spaces", ""] {
            XCTAssertThrowsError(try SSHConnectionChannel(directory: directory, generation: generation, host: host, port: 22, username: "ops"))
        }
        for port in [0, 65536] {
            XCTAssertThrowsError(try SSHConnectionChannel(directory: directory, generation: generation, host: "127.0.0.1", port: port, username: "ops"))
        }
        XCTAssertThrowsError(try SSHConnectionChannel(directory: directory, generation: generation, host: "127.0.0.1", port: 22, username: "ops\nroot"))
    }
}
