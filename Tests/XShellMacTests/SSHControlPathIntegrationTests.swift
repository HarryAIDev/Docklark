import Foundation
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SSHControlPathIntegrationTests: XCTestCase {
    func testSessionBridgeCreatesCompactPrivateDirectoryAndCleansItUp() async throws {
        let bridge = try SessionBridge(executable: "/usr/bin/true")
        defer { bridge.close() }
        XCTAssertEqual(bridge.directoryPath.utf8.count, 46)
        XCTAssertEqual(bridge.socketPath, bridge.directoryPath + "/control")
        let attributes = try FileManager.default.attributesOfItem(atPath: bridge.directory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bridge.socketPath))
        let ticket = UUID()
        // Match SSHSession.startRemote's production filename, not a shortened test fixture.
        let path = try SSHConnectionChannel.socketPath(directoryPath: bridge.directoryPath, generation: ticket)
        XCTAssertEqual(path.utf8.count, 75)
        XCTAssertLessThanOrEqual(("/private" + path + ".0123456789abcdef").utf8CString.count, 104)
        XCTAssertTrue(SSHControlPath.isSafeForMultiplexing(path))
        let options = RemoteMetricsCommand.masterOptions(socketPath: path)
        let arguments = bridge.connectionArguments(options + ["example.test"], ticket: ticket)
        XCTAssertTrue(arguments.contains("ControlPath=\(path)"))
        XCTAssertTrue(arguments.contains { $0.hasPrefix("LocalCommand=") && $0.contains(bridge.socketPath) })
        bridge.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: bridge.directory.path))
    }
}
