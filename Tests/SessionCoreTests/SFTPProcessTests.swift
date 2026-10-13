import Foundation
import XCTest
@testable import SessionCore

final class SFTPProcessTests: XCTestCase {
    private func transport(_ script: String, timeout: TimeInterval = 1, token: SFTPCancellation = SFTPCancellation()) throws -> SFTPProcessTransport {
        try SFTPProcessTransport(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], cancellation: token, timeout: timeout)
    }
    func testFragmentedBinaryFramesAreReassembled() throws {
        let child = try transport(#"printf '\000\000'; sleep 0.02; printf '\000\005\002'; sleep 0.02; printf '\000\000\000\003'"#)
        defer { child.close() }
        XCTAssertEqual(try child.receive(), Data([2, 0, 0, 0, 3]))
    }
    func testLargeStderrDoesNotBlockProtocolOutput() throws {
        let child = try transport(#"i=0; while [ "$i" -lt 3000 ]; do printf 'abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789\n' >&2; i=$((i + 1)); done; printf '\000\000\000\005\002\000\000\000\003'"#, timeout: 5)
        defer { child.close() }; XCTAssertEqual(try child.receive(), Data([2, 0, 0, 0, 3]))
    }
    func testOversizedPacketFailsWithoutAllocatingItsClaimedLength() throws {
        let child = try transport(#"printf '\177\377\377\377'"#); defer { child.close() }
        XCTAssertThrowsError(try child.receive()) { XCTAssertEqual($0 as? SFTPError, .invalidPacket) }
    }
    func testEOFHalfwayThroughPacketFails() throws {
        let child = try transport(#"printf '\000\000\000\005\002'"#); defer { child.close() }
        XCTAssertThrowsError(try child.receive())
    }
    func testNoResponseTimesOut() throws {
        let child = try transport("exec sleep 3", timeout: 0.15); defer { child.close() }
        XCTAssertThrowsError(try child.receive()) { XCTAssertEqual($0 as? SFTPError, .timeout) }
    }
    func testCancellationInterruptsReadWait() throws {
        let token = SFTPCancellation(), child = try transport("exec sleep 3", timeout: 5, token: token)
        defer { child.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { token.cancel() }
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try child.receive()) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }
    func testBlockedStdinTimesOutInsteadOfHangingWorker() throws {
        let child = try transport("exec sleep 3", timeout: 0.15); defer { child.close() }
        XCTAssertThrowsError(try child.send(Data(repeating: 1, count: SFTPWire.maximumPacket))) { XCTAssertEqual($0 as? SFTPError, .timeout) }
    }
    func testClosedPeerStdinThrowsInsteadOfDeliveringSIGPIPE() throws {
        let child = try transport("exec 0<&-; exec sleep 1", timeout: 2); defer { child.close() }
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertThrowsError(try child.send(Data(repeating: 1, count: SFTPWire.maximumPacket)))
    }
    func testMissingExecutableFailsAndCloseIsIdempotent() throws {
        XCTAssertThrowsError(try SFTPProcessTransport(executable: URL(fileURLWithPath: "/no-such-docklark-test-executable"), arguments: [], cancellation: SFTPCancellation()))
        let child = try transport("exit 0"); child.close(); child.close()
        XCTAssertThrowsError(try child.receive())
    }
    func testPreCancelledOperationNeverLaunchesProcess() {
        let token = SFTPCancellation(); token.cancel()
        XCTAssertThrowsError(try transport("exit 0", token: token)) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
    }
    func testBinaryStdinAndStdoutRoundTrip() throws {
        let child = try transport("exec cat"); defer { child.close() }
        let payload = Data([1, 0, 255, 10, 13, 34, 39])
        try child.send(payload); XCTAssertEqual(try child.receive(), payload)
    }

}
