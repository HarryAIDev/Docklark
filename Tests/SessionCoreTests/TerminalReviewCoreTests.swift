import XCTest
@testable import SessionCore

final class TerminalReviewCoreTests: XCTestCase {
    func testShellMetadataRequiresValidDirectoryAndPairedCommandCompletion() {
        var state = ShellIntegrationState()
        XCTAssertFalse(state.consume(code: 133, payload: "D;0"))
        XCTAssertEqual(state.completedCommands, 0)
        state.consume(code: 7, payload: "file://entry.example/tmp/%E4%B8%AD%E6%96%87%20a")
        XCTAssertEqual(state.directory?.path, "/tmp/中文 a")
        let valid = state.directory
        for value in ["https://wrong/tmp", "file://host/tmp/%0A", "file://host/tmp?q=x", "file://host/tmp\u{1b}"] {
            state.consume(code: 7, payload: value); XCTAssertEqual(state.directory, valid)
        }
        state.consume(code: 133, payload: "C")
        XCTAssertTrue(state.commandRunning)
        XCTAssertTrue(state.consume(code: 133, payload: "D;7"))
        XCTAssertEqual(state.exitStatus, 7); XCTAssertEqual(state.completedCommands, 1)
        XCTAssertFalse(state.consume(code: 133, payload: "D;0"))
        XCTAssertFalse(TerminalSessionState.disconnected.acceptsInput)
    }
    func testLinksAllowOnlyBoundedExplicitHTTPDestinations() {
        for value in ["https://example.com/path?x=1", "http://127.0.0.1:8080/"] { XCTAssertNotNil(TerminalLinkPolicy.url(value)) }
        for value in ["file:///etc/passwd", "javascript:alert(1)", "ssh://host", "https://user:password@example.com", "https://example.com/\n", "https:///", "https://" + String(repeating: "x", count: 9000)] {
            XCTAssertNil(TerminalLinkPolicy.url(value), value.prefix(50).description)
        }
    }
    func testCancelledOrTimedOutUploadUsesFreshCleanupChannel() throws {
        for cancel in [true, false] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("test.bin")
            try Data(repeating: 1, count: 100_000).write(to: file)
            let peer = SFTPTestServer(), token = SFTPCancellation()
            let client = try SFTPClient(transport: peer, cancellation: token)
            var cleanups = 0
            client.cleanupFactory = { freshToken in
                XCTAssertFalse(freshToken.isCancelled); cleanups += 1
                return try SFTPClient(transport: SFTPTestServer(store: peer.store), cancellation: freshToken)
            }
            peer.before = { type in if type == 6 && !cancel { throw SFTPError.timeout } }
            peer.onWrite = { if cancel { token.cancel() } }
            XCTAssertThrowsError(try client.upload(file, to: "/home")) {
                XCTAssertEqual($0 as? SFTPError, cancel ? .cancelled : .timeout)
            }
            XCTAssertEqual(cleanups, 1); XCTAssertTrue(client.temporaryFileIssues.isEmpty)
            XCTAssertFalse(peer.nodes.keys.contains { $0.hasSuffix(".part") || $0 == "/home/test.bin" })
        }
    }
    func testUnreachableCleanupRetainsExactTemporaryPathAndFailureReason() throws {
        let peer = SFTPTestServer(), token = SFTPCancellation()
        let client = try SFTPClient(transport: peer, cancellation: token)
        client.cleanupFactory = { _ in throw SFTPError.unavailable("test entry disconnected") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("data")
        try Data(repeating: 2, count: 100_000).write(to: file)
        peer.onWrite = { token.cancel() }
        XCTAssertThrowsError(try client.upload(file, to: "/home"))
        let issue = try XCTUnwrap(client.temporaryFileIssues.first)
        XCTAssertTrue(issue.path.hasPrefix("/home/.docklark-")); XCTAssertTrue(issue.path.hasSuffix(".part"))
        XCTAssertNotNil(peer.nodes[issue.path]); XCTAssertTrue(issue.reason.contains("test entry disconnected"))
        XCTAssertNil(peer.nodes["/home/data"])
    }
}
