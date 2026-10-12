import XCTest
@testable import SessionCore

final class SSHLaunchConfigurationTests: XCTestCase {
    func testCustomBastionPort() throws {
        let c = try SSHLaunchConfiguration(host: "bastion.example", port: "29112", username: "tester")
        XCTAssertEqual(c.executable, "/usr/bin/ssh")
        XCTAssertEqual(c.port, 29112)
        XCTAssertEqual(c.arguments.suffix(5), ["-p", "29112", "-l", "tester", "bastion.example"])
    }
    func testHostKeyCheckingIsNotDisabled() throws {
        let c = try configuration()
        XCTAssertTrue(c.arguments.contains("StrictHostKeyChecking=ask"))
        XCTAssertFalse(c.arguments.contains("StrictHostKeyChecking=no"))
    }
    func testNoShellOrUserConfigExecution() throws {
        let c = try configuration()
        XCTAssertEqual(Array(c.arguments.prefix(2)), ["-F", "/dev/null"])
        XCTAssertTrue(c.arguments.contains("PermitLocalCommand=no"))
        XCTAssertFalse(c.arguments.contains("-c"))
    }
    func testForwardingAndMultiplexingDisabled() throws {
        let args = try configuration().arguments
        for option in ["ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes", "ControlMaster=no", "ControlPath=none"] {
            XCTAssertTrue(args.contains(option))
        }
    }
    func testBinarySessionHasNoSSHEscapeCharacter() throws {
        XCTAssertTrue(try configuration().arguments.contains("EscapeChar=none"))
    }
    func testIPv6Host() throws {
        XCTAssertEqual(try configuration(host: "2001:db8::1").host, "2001:db8::1")
        XCTAssertEqual(try configuration(host: "fe80::1%en0").host, "fe80::1%en0")
    }
    func testHostValidation() {
        for host in ["", "-oProxyCommand=anything", "host;id", "host\nother", "ssh://example.com", "user@host", "host $(id)", "[::1]", "服务器.example"] {
            XCTAssertThrowsError(try configuration(host: host), host)
        }
    }
    func testHostAndPortMustBeSeparate() {
        XCTAssertThrowsError(try configuration(host: "host.example:2222"))
        XCTAssertThrowsError(try configuration(host: "192.0.2.1:22"))
    }
    func testPortValidation() {
        for port in ["", "0", "65536", "-1", "+22", "22.0", "22 -o x", "99999999999999999999999999"] {
            XCTAssertThrowsError(try configuration(port: port), port)
        }
    }
    func testPortBoundaries() throws {
        XCTAssertEqual(try configuration(port: "1").port, 1)
        XCTAssertEqual(try configuration(port: "65535").port, 65535)
    }
    func testUsernameValidation() {
        for user in ["", "-bad", "two users", "a\nb", "a\u{0}b"] {
            XCTAssertThrowsError(try configuration(username: user), user)
        }
    }
    func testUsernameIsSeparateArgument() throws {
        let user = "user@domain"
        let args = try configuration(username: user).arguments
        XCTAssertEqual(args[args.firstIndex(of: "-l")! + 1], user)
    }
    func testIdentityWithSpacesRemainsSingleArgument() throws {
        let path = "/Users/test/SSH Keys/key with spaces"
        let c = try configuration(identity: path)
        XCTAssertEqual(c.arguments[c.arguments.firstIndex(of: "-i")! + 1], path)
        XCTAssertTrue(c.arguments.contains("IdentitiesOnly=yes"))
    }
    func testIdentityValidation() {
        for path in ["~/.ssh/id_ed25519", "./key", "/tmp/key\nother", "/tmp/key\u{0}"] {
            XCTAssertThrowsError(try configuration(identity: path), path)
        }
    }
    func testEmptyIdentityAllowsInteractiveAuthentication() throws {
        let c = try configuration()
        XCTAssertNil(c.identityFile)
        XCTAssertFalse(c.arguments.contains("BatchMode=yes"))
        XCTAssertFalse(c.arguments.contains("-i"))
    }
    func testTrimFormFields() throws {
        let c = try configuration(host: " host.example ", port: " 22 ", username: " tester ")
        XCTAssertEqual(c.host, "host.example")
        XCTAssertEqual(c.username, "tester")
        XCTAssertEqual(c.port, 22)
    }
    private func configuration(host: String = "host.example", port: String = "22", username: String = "tester", identity: String = "") throws -> SSHLaunchConfiguration {
        try SSHLaunchConfiguration(host: host, port: port, username: username, identityFile: identity)
    }
}
