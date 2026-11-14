import Foundation
import XCTest
@testable import SessionCore

final class SSHAssetNATTests: XCTestCase {
    private func bootstrap(host: String = "203.0.113.80", username: String = "root", addresses: String = "192.0.2.84 192.0.2.150",
                           connection: String? = "198.51.100.51 42100 192.0.2.84 22") throws -> SSHAssetBootstrap {
        var value = SSHAssetBootstrap(asset: try XCTUnwrap(SSHAssetEndpoint(title: "ssh://root@" + host)))
        _ = try value.consume(Data("Opt> ".utf8))
        let command = try XCTUnwrap(value.consume(Data(("\u{1b}]2;ssh://root@" + host + "\u{7}").utf8)))
        let start = try XCTUnwrap(command.range(of: "DocklarkAI="))
        let nonce = command[start.upperBound...].prefix(while: { $0 != ":" })
        var fields = ["lab-dashboard-test", username, addresses, "test-boot-identity"]
        if let connection { fields.append("SSH_CONNECTION=" + connection) }
        // Echoed source is not an execution receipt.
        _ = try value.consume(Data(command.utf8)); XCTAssertNil(value.identity)
        let receipt = "\u{1b}]1337;DocklarkAI=\(nonce):BEGIN\u{7}" + fields.joined(separator: "\r\n")
            + "\r\n\u{1b}]1337;DocklarkAI=\(nonce):END:0\u{7}"
        for chunk in stride(from: 0, to: receipt.utf8.count, by: 17) {
            let bytes = Array(receipt.utf8)
            _ = try value.consume(Data(bytes[chunk..<min(chunk + 17, bytes.count)]))
        }
        return value
    }

    func testPublicNATAssetUsesAuthenticatedSSHServerEndpointEvidence() throws {
        let value = try bootstrap()
        XCTAssertEqual(value.identity, ["lab-dashboard-test", "root", "192.0.2.84 192.0.2.150", "test-boot-identity"])
        let guardCommand = SSHAssetBootstrap.guardCommand(try XCTUnwrap(value.identity))
        XCTAssertTrue(guardCommand.contains("test-boot-identity"))
        XCTAssertTrue(guardCommand.contains("lab-dashboard-test"))
    }

    func testNATAddressMismatchStillFailsWithoutSSHConnectionEvidence() {
        XCTAssertThrowsError(try bootstrap(connection: nil))
        XCTAssertThrowsError(try bootstrap(connection: ""))
        XCTAssertThrowsError(try bootstrap(connection: "198.51.100.51 42100 192.0.2.85 22"))
        XCTAssertThrowsError(try bootstrap(username: "other"))
    }

    func testMalformedSSHConnectionEvidenceCannotAuthorizeAnAsset() {
        for connection in ["peer 42100 192.0.2.84 22", "198.51.100.51 bad 192.0.2.84 22",
                           "198.51.100.51 0 192.0.2.84 22", "198.51.100.51 42100 192.0.2.84 65536",
                           "198.51.100.51 42100 192.0.2.84 22 trailing", "198.51.100.51 42100 0.0.0.0 22",
                           "198.51.100.51 42100 192.0.2.84\u{0}other 22"] {
            XCTAssertThrowsError(try bootstrap(connection: connection), connection)
        }
    }

    func testSameNetworkRetainsExistingIdentityReceipts() throws {
        XCTAssertNotNil(try bootstrap(host: "192.0.2.240", addresses: "192.0.2.240 192.0.2.150", connection: nil).identity)
    }

    func testDNSAndIPv6AssetsUseTheSameEndpointEvidence() throws {
        XCTAssertNotNil(try bootstrap(host: "asset.example", addresses: "192.0.2.84", connection: "192.0.2.10 42100 192.0.2.84 22").identity)
        XCTAssertNotNil(try bootstrap(host: "asset.example", addresses: "2001:db8::84", connection: "2001:db8::10 42100 2001:0db8:0:0:0:0:0:84 22").identity)
        XCTAssertNotNil(try bootstrap(connection: "::ffff:198.51.100.51 42100 ::ffff:192.0.2.84 22").identity)
    }
}
