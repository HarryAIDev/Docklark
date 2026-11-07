import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AITerminalExecutionTests: XCTestCase {
    private func connected() async throws -> TerminalFixture {
        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }
        try await fixture.local(); let port = try fixture.startServer()
        try await Task.sleep(for: .milliseconds(150)); fixture.type(fixture.connectCommand(port: port))
        try await fixture.wait { fixture.session.state == .connected }; try await fixture.waitForInteractiveShell()
        return fixture
    }
    func testCommandExecutesInVisiblePTYAndCapturesItsRealOutputAndExit() async throws {
        let f = try await connected(), generation = f.session.inputGeneration
        let result = try await f.session.executeAICommand("printf 'AI_REAL_PTY_OK\\n'; printf 'SECOND_COMMAND_OK\\n'", generation: generation, timeout: 5)
        XCTAssertEqual(result.exitCode, 0); XCTAssertTrue(result.output.contains("AI_REAL_PTY_OK")); XCTAssertTrue(result.output.contains("SECOND_COMMAND_OK"))
        XCTAssertTrue(f.output.contains("AI_REAL_PTY_OK")); XCTAssertTrue(f.output.contains("printf"))
        XCTAssertFalse(f.output.contains("DocklarkAI="), "终端呈现实际命令与真实输出，内部回执不应占用屏幕")
        let failed = try await f.session.executeAICommand("printf 'ACTUAL_FAILURE\\n'; exit 7", generation: generation, timeout: 5)
        XCTAssertEqual(failed.exitCode, 7); XCTAssertTrue(failed.output.contains("ACTUAL_FAILURE"))
    }
    func testCancellationReleasesOwnedTerminalAndUnsubmittedInputIsProtected() async throws {
        let f = try await connected()
        f.type("echo draft")
        do { _ = try await f.session.executeAICommand("echo WRONG", generation: f.session.inputGeneration); XCTFail("Draft must not be overwritten") } catch { XCTAssertTrue(f.session.hasPendingTerminalInput) }
        f.type("\u{15}")
        let task = Task { try await f.session.executeAICommand("sleep 20", generation: f.session.inputGeneration, timeout: 30) }
        try await f.wait { f.session.isAIExecuting }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled task must not succeed") } catch is CancellationError {} catch { XCTFail("Unexpected \(error)") }
        XCTAssertFalse(f.session.isAIExecuting); XCTAssertEqual(f.session.state, .connected)
    }
}
