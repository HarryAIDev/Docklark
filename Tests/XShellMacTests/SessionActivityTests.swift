import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class SessionActivityTests: XCTestCase {
    func testGenerationIsolationAndBoundedTrafficPublication() {
        let generation = UUID()
        var time = 1.0, viewed = false, unreadChanges = 0, trafficChanges = 0
        let activity = SessionActivityController(generation: generation, clock: { time }, automaticTicks: false)
        activity.isViewed = { viewed }
        activity.onUnreadChanged = { unreadChanges += 1 }
        activity.onTrafficChanged = { trafficChanges += 1 }
        for _ in 0..<1000 { activity.recordOutput(generation: generation); activity.recordReceived(generation: generation) }
        XCTAssertEqual(unreadChanges, 1); XCTAssertEqual(trafficChanges, 1)
        time = 1.05; activity.recordSent(generation: generation)
        XCTAssertEqual(trafficChanges, 1)
        time = 1.11; activity.tick(); XCTAssertTrue(activity.traffic.isSending); XCTAssertEqual(trafficChanges, 2)
        time = 1.4; activity.tick(); XCTAssertFalse(activity.traffic.isActive); XCTAssertEqual(trafficChanges, 3)
        let newGeneration = UUID(); activity.resetTransport(generation: newGeneration)
        activity.markRead(); XCTAssertEqual(unreadChanges, 2)
        activity.recordOutput(generation: generation); activity.recordSent(generation: generation); activity.recordReceived(generation: generation)
        XCTAssertFalse(activity.state.hasUnreadOutput); XCTAssertNil(activity.state.lastSentAt); XCTAssertNil(activity.state.lastReceivedAt)
        viewed = true; activity.recordOutput(generation: newGeneration); XCTAssertFalse(activity.state.hasUnreadOutput)
        viewed = false; activity.recordOutput(generation: newGeneration); XCTAssertTrue(activity.state.hasUnreadOutput)
        activity.resetTransport(generation: UUID()); XCTAssertTrue(activity.state.hasUnreadOutput)
    }

    func testResizeSearchAndHistoryCallbacksDoNotMarkNewOutput() throws {
        _ = NSApplication.shared
        let session = try SSHSession(profile: ConnectionProfile(name: "离线", host: "example.invalid", username: "offline"))
        defer { session.close() }
        session.terminal.feed(text: "offline fixture")
        session.onOutputChanged?(); session.terminal.onHistoryChanged?()
        session.sizeChanged(source: session.terminal, newCols: 100, newRows: 30)
        session.rangeChanged(source: session.terminal, startY: 0, endY: 1)
        XCTAssertFalse(session.activity.state.hasUnreadOutput)
        session.send(source: session.terminal, data: Array("ignored".utf8)[...])
        XCTAssertNil(session.activity.state.lastSentAt)
    }

    func testRealLocalPTYOutputAndSuccessfulWritesDriveActivityAndCloseInvalidatesIt() async throws {
        let fixture = try TerminalFixture()
        do {
            try await fixture.local()
            let session = fixture.session
            XCTAssertTrue(session.activity.state.hasUnreadOutput)
            XCTAssertNotNil(session.activity.state.lastReceivedAt)
            XCTAssertEqual(session.statusPresentation.transport, .local)
            session.activity.markRead()
            let before = ProcessInfo.processInfo.systemUptime
            fixture.type("printf 'DOCKLARK_ACTIVITY_OK\\n'\r")
            try await fixture.wait {
                fixture.output.contains("DOCKLARK_ACTIVITY_OK") && (session.activity.state.lastSentAt ?? 0) >= before &&
                    (session.activity.state.lastReceivedAt ?? 0) >= before
            }
            XCTAssertTrue(session.activity.state.hasUnreadOutput)
            let oldGeneration = session.inputGeneration
            session.close(); session.activity.markRead()
            XCTAssertNotEqual(session.activity.generation, oldGeneration)
            XCTAssertFalse(session.activity.traffic.isActive)
            session.activity.recordOutput(generation: oldGeneration); session.activity.recordReceived(generation: oldGeneration)
            session.send(source: session.terminal, data: Array("ignored".utf8)[...])
            XCTAssertFalse(session.activity.state.hasUnreadOutput); XCTAssertNil(session.activity.state.lastSentAt)
            await fixture.cleanup()
        } catch { await fixture.cleanup(); throw error }
    }
}
