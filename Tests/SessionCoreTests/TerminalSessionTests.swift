import XCTest
@testable import SessionCore

final class TerminalSessionTests: XCTestCase {
    private let config = "hostname example.invalid\nuser tester\nport 2222\ncontrolmaster false\ncontrolpath none\ncontrolpersist no\nforkafterauthentication no\nsessiontype default\n"
    func testManualSSHArgumentsStayAnArrayAndResolveAliases() throws {
        for args in [["alias"], ["-p2222", "-l", "tester", "-i", "/tmp/a key", "alias"],
                     ["-J", "bastion", "tester@host", "-p", "2222"], ["--", "alias"]] {
            let request = try XCTUnwrap(ManualSSHInvocation(arguments: args, directory: "/tmp/a dir", resolvedConfiguration: config))
            XCTAssertEqual(request.arguments, args); XCTAssertEqual(request.directory, "/tmp/a dir")
            XCTAssertEqual(request.endpoint, "tester @ example.invalid : 2222")
        }
    }
    func testNoninteractiveAndConflictingSSHIsNotTakenOver() {
        for args in [[], ["host", "reboot"], ["-N", "host"], ["-f", "host"], ["-W", "host:22", "jump"],
                     ["-s", "host", "sftp"], ["-O", "exit", "host"], ["-V"], ["-p"]] {
            XCTAssertFalse(ManualSSHInvocation.isInteractiveCandidate(args), "\(args)")
        }
        for line in ["localcommand echo user-hook", "remotecommand top", "controlpath /tmp/mux", "controlmaster auto",
                     "controlpersist 60", "forkafterauthentication yes", "sessiontype none"] {
            XCTAssertNil(ManualSSHInvocation(arguments: ["alias"], directory: "/tmp", resolvedConfiguration: config + line + "\n"), line)
        }
    }
    func testInputAndRemoteStateAreSeparate() {
        XCTAssertTrue(TerminalSessionState.local.acceptsInput); XCTAssertFalse(TerminalSessionState.local.isRemote)
        XCTAssertTrue(TerminalSessionState.connecting.acceptsInput)
        XCTAssertNotEqual(TerminalSessionState.connecting.indicator, TerminalSessionState.connected.indicator)
        for state in [TerminalSessionState.idle, .switching, .closing, .closed, .localFailed] { XCTAssertFalse(state.acceptsInput) }
    }
    func testManualConnectionOnlyCarriesTerminalAndAgentEnvironment() throws {
        let request = try XCTUnwrap(ManualSSHInvocation(arguments: ["alias"], directory: "/tmp", resolvedConfiguration: config,
            environment: ["SSH_AUTH_SOCK": "/tmp/test-agent", "PATH": "/usr/bin:/bin", "SSH_ASKPASS": "/test/helper",
                          "DOCKLARK_PROFILE_ID": "old-profile", "SECRET_FOR_TEST": "do-not-copy"]))
        XCTAssertEqual(request.environment, ["SSH_AUTH_SOCK": "/tmp/test-agent", "PATH": "/usr/bin:/bin"])
    }
}
