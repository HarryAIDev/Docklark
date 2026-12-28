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
    func testCancellingWhileSendingLongAICommandDropsRemainingInputAndReleasesShell() async throws {
        let f = try await connected(), generation = f.session.inputGeneration
        let marker = f.directory.appendingPathComponent("cancelled-write")
        let command = String(repeating: ":\n", count: 7500) + "printf unexpected > " + ShellArgument.quote(marker.path)
        let task = Task { try await f.session.executeAICommand(command, generation: generation, timeout: 8) }
        try await f.wait { f.session.isAIExecuting }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled command should not execute") }
        catch is CancellationError {}
        try await Task.sleep(for: .milliseconds(150))
        let next = try await f.session.executeAICommand("printf SHELL_READY", generation: generation, timeout: 5)
        XCTAssertEqual(next.output, "SHELL_READY")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testApprovalSheetsAndDirectExecutionUseTheSameVerifiedSSHSession() async throws {
        let f = try await connected()
        let workspace = SessionWindowController(store: CatalogStore(url: f.directory.appendingPathComponent("catalog.json")),
                                                allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        var layout = workspace.layout; layout.insert(f.session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(f.session))
        workspace.showWindow(nil)
        defer { workspace.window?.close() }
        let window = try XCTUnwrap(workspace.window)
        let target = try XCTUnwrap(AIEnvironmentSnapshot.capture(workspace).target)
        let executor = AIRemoteExecutor(workspace: workspace)
        let directory = f.directory.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try "SDK version 42\nOther\n".write(to: directory.appendingPathComponent("out.log"), atomically: true, encoding: .utf8)
        let physical = try XCTUnwrap(realpath(directory.path, nil))
        defer { free(physical) }
        let root = String(cString: physical)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        // The loopback server forces an interactive shell. Confirm the separate, one-time PTY probe.
        let resolution = Task { try await executor.resolveDirectory(target) }
        defer { resolution.cancel() }
        try await f.wait({ window.attachedSheet != nil }, timeout: 12)
        let prompt = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(descendants(try XCTUnwrap(prompt.contentView)).contains { ($0 as? NSButton)?.title == "已在目标 Shell，继续" })
        window.endSheet(prompt, returnCode: .alertFirstButtonReturn)
        _ = try await resolution.value

        func run(_ call: AIToolCall, mode: AIAgentMode, expectSheet: Bool) async throws -> AIToolRecord {
            let execution = try AIToolExecution(call, directory: root, mode: mode)
            var finished = false
            let task = Task {
                defer { finished = true }
                return try await executor.execute(execution, target: target)
            }
            defer { task.cancel() }
            try await f.wait { finished || window.attachedSheet != nil }
            XCTAssertEqual(window.attachedSheet != nil, expectSheet)
            if let sheet = window.attachedSheet {
                let command = descendants(try XCTUnwrap(sheet.contentView)).first { $0.identifier?.rawValue == "Docklark.AI.Approval.Command" } as? NSTextView
                XCTAssertEqual(command?.string, execution.displayCommand)
                window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            }
            return try await task.value
        }
        let query = AIToolCall(id: "query", name: "get_disk_usage", arguments: "{}")
        let log = AIToolCall(id: "log", name: "propose_command", arguments: #"{"command":"grep -iaE 'sdk version|sdk v[0-9]|firmware|version:' out.log | tail -6","purpose":"查日志"}"#)
        let write = AIToolCall(id: "write", name: "propose_command", arguments: #"{"command":"printf TRUSTED_OK > result.txt","purpose":"测试写入"}"#)
        let rejectedQuery = try await run(query, mode: .confirm, expectSheet: true)
        XCTAssertEqual(rejectedQuery.approvalDenied, true)
        let filtered = try await run(log, mode: .readOnly, expectSheet: false)
        XCTAssertEqual(filtered.exitCode, 0); XCTAssertTrue(filtered.output.contains("SDK version 42"), filtered.output)
        let rejectedWrite = try await run(write, mode: .readOnly, expectSheet: true)
        let result = directory.appendingPathComponent("result.txt")
        XCTAssertEqual(rejectedWrite.approvalDenied, true); XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
        let acceptedWrite = try await run(write, mode: .trusted, expectSheet: false)
        XCTAssertEqual(acceptedWrite.exitCode, 0); XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), "TRUSTED_OK")

        f.type("/bin/sh\r")
        f.type("printf 'NESTED_'\"READY\\n\"\r")
        try await f.wait { f.output.contains("NESTED_READY") }
        let stale = AIToolCall(id: "stale", name: "propose_command", arguments: #"{"command":"printf WRONG > result.txt","purpose":"验证目标绑定"}"#)
        do { _ = try await run(stale, mode: .trusted, expectSheet: false); XCTFail("A changed foreground shell must invalidate the task") }
        catch { XCTAssertTrue(error.localizedDescription.contains("已切换"), error.localizedDescription) }
        XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), "TRUSTED_OK")
        f.type("exit\r")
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
    func testForegroundProbeFollowsNestedShellWithoutAnExecChannel() async throws {
        let f = try await connected(), generation = f.session.inputGeneration
        let directory = f.directory.appendingPathComponent("中文 target directory").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        _ = try await f.session.executeAICommand("cd " + ShellArgument.quote(directory), generation: generation)
        // cd inside a captured subshell must not change the user's own Shell.
        f.type("cd " + ShellArgument.quote(directory) + "; printf 'CWD_'\"READY\\n\"\r")
        try await f.wait { f.output.contains("CWD_READY") }
        let first = try await f.session.readAIContextFromTerminal(generation: generation)
        XCTAssertEqual(first.directory, directory.hasPrefix("/var/") ? "/private" + directory : directory)
        XCTAssertEqual(first.source, "foreground-terminal")
        XCTAssertTrue(first.terminalDevice?.hasPrefix("/dev/") == true)
        let repeated = try await f.session.readAIContextFromTerminal(generation: generation)
        XCTAssertTrue(first.isSameShell(as: repeated), "每次探测必须保留同一个真实 Shell PID")
        f.type("/bin/sh\r")
        f.type("printf 'NESTED_'\"READY\\n\"\r")
        try await f.wait { f.output.contains("NESTED_READY") }
        let nested = try await f.session.readAIContextFromTerminal(generation: generation)
        XCTAssertEqual(nested.directory, first.directory); XCTAssertNotEqual(nested.pid, first.pid)
        XCTAssertFalse(first.isSameShell(as: nested), "切换嵌套 Shell 后，旧任务目标必须失效")
        let actual = try await f.session.executeAICommand("pwd -P; uname -s", generation: generation)
        XCTAssertTrue(actual.output.contains(first.directory)); XCTAssertTrue(actual.output.contains("Darwin"))
        XCTAssertTrue(f.output.contains("ps -p $$")); XCTAssertFalse(f.output.contains("DocklarkAI="))
        f.type("exit\r")
    }
    func testLongScriptExecutesWhenRemoteShellUsesCanonicalInput() async throws {
        let f = try await connected()
        f.type("/bin/sh --noediting -i\r")
        f.type("printf 'CANON_'\"READY\\n\"\r")
        try await f.wait { f.output.contains("CANON_READY") }
        let script = String(repeating: ":\n", count: 6500) + "printf 'LONG_SCRIPT_COMPLETED\\n'"
        let result = try await f.session.executeAICommand(script, generation: f.session.inputGeneration, timeout: 8)
        XCTAssertEqual(result.exitCode, 0); XCTAssertTrue(result.output.contains("LONG_SCRIPT_COMPLETED"))
        XCTAssertTrue(f.output.contains("LONG_SCRIPT_COMPLETED")); XCTAssertFalse(f.output.contains("DocklarkAI="))
        f.type("exit\r")
    }
}
