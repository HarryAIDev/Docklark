import XCTest
@testable import SessionCore

final class TerminalActivityStateTests: XCTestCase {
    func testUnreadOutputChangesOnlyOnceUntilViewed() {
        var state = TerminalActivityState()
        XCTAssertFalse(state.recordOutput(isViewed: true))
        XCTAssertTrue(state.recordOutput(isViewed: false))
        for _ in 0..<1000 { XCTAssertFalse(state.recordOutput(isViewed: false)) }
        XCTAssertTrue(state.hasUnreadOutput)
        XCTAssertTrue(state.markRead()); XCTAssertFalse(state.markRead())
        XCTAssertTrue(state.recordOutput(isViewed: false))
        XCTAssertTrue(state.recordOutput(isViewed: true)); XCTAssertFalse(state.hasUnreadOutput)
    }
    func testIndependentTrafficPulsesExpireAndExtend() {
        var state = TerminalActivityState()
        state.recordSent(at: 10); state.recordReceived(at: 10.1)
        XCTAssertEqual(state.traffic(at: 10.24), .init(isSending: true, isReceiving: true))
        XCTAssertEqual(state.traffic(at: 10.25), .init(isReceiving: true))
        state.recordReceived(at: 10.3)
        XCTAssertTrue(state.traffic(at: 10.54).isReceiving)
        XCTAssertFalse(state.traffic(at: 10.56).isActive)
        XCTAssertFalse(state.traffic(at: 9).isActive)
    }
    func testTransportResetPreservesUnreadAndNewTabStartsClean() {
        var state = TerminalActivityState()
        state.recordOutput(isViewed: false); state.recordSent(at: 1); state.recordReceived(at: 1)
        state.resetTraffic()
        XCTAssertFalse(state.traffic(at: 1.1).isActive); XCTAssertTrue(state.hasUnreadOutput)
        XCTAssertFalse(TerminalActivityState().hasUnreadOutput)
    }
    func testSessionStatusUsesProtocolAndTerminalGridWithoutInventingHomeData() {
        let remote = SessionStatusPresentation(state: .connected, columns: 144, rows: 35)
        XCTAssertEqual(remote.transport, .ssh2); XCTAssertEqual(remote.terminalType, "xterm-256color")
        XCTAssertEqual(remote.dimensions, "144×35")
        XCTAssertEqual(SessionStatusPresentation(state: .local, columns: 80, rows: 24).transport, .local)
        let home = SessionStatusPresentation()
        XCTAssertNil(home.transport); XCTAssertNil(home.terminalType); XCTAssertNil(home.dimensions)
        XCTAssertNil(SessionStatusPresentation(state: .idle, columns: 0, rows: 0).dimensions)
    }
}
