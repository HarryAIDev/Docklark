import Foundation
import XCTest
@testable import SessionCore

final class AICommandApprovalTests: XCTestCase {
    private let logQuery = "grep -iaE 'sdk version|sdk v[0-9]|firmware|version:' out.log | tail -6"

    private func proposal(_ text: String) throws -> AIToolCall {
        let data = try JSONEncoder().encode(["command": text, "purpose": "只读查询"])
        return AIToolCall(id: "proposal", name: "propose_command", arguments: String(decoding: data, as: UTF8.self))
    }

    func testApprovalDependsOnTheModeAndValidatedCommandRatherThanTheModelDescription() throws {
        let queries = [
            AIToolCall(id: "disk", name: "get_disk_usage", arguments: "{}"),
            .init(id: "pwd", name: "run_readonly_command", arguments: #"{"command":"pwd"}"#),
            try proposal("df -h ."), try proposal(logQuery)
        ]
        let changes = try ["printf test > fixture.txt", "sh -c 'echo test'", "systemctl restart example"].map(proposal)
        for call in queries + changes {
            XCTAssertTrue(try AIToolExecution(call, directory: "/tmp", mode: .confirm).requiresConfirmation)
            let automatic = try AIToolExecution(call, directory: "/tmp", mode: .readOnly)
            XCTAssertEqual(automatic.requiresConfirmation, changes.contains(call), call.arguments)
            XCTAssertEqual(automatic.isReadOnly, queries.contains(call), call.arguments)
            let trusted = try AIToolExecution(call, directory: "/tmp", mode: .trusted)
            XCTAssertFalse(trusted.requiresConfirmation)
            XCTAssertEqual(trusted.command, try AIToolPolicy.command(for: call, root: "/tmp"))
            XCTAssertThrowsError(try AIToolExecution(call, directory: "/tmp", mode: .suggest))
        }
    }

    func testUnknownCommandsAndShellOperatorsStillRequireApproval() throws {
        let escaped = try XCTUnwrap(AIReadOnlyCommand.logFilter(#"grep -E "sdk\.v[0-9]" out.log | tail -6"#))
        XCTAssertEqual(escaped.commands.first, ["grep", "-E", "--", #"sdk\.v[0-9]"#])
        for text in [
            "grep -f input out.log | tail -6", "grep -r secret out.log | tail -6",
            "grep x ../out.log | tail -6", "grep x /tmp/out.log | tail -6",
            "grep x .env.log | tail -6", "grep x credentials.log | tail -6",
            "grep x out.log | tail -201", "grep x out.log | tail -f", "grep x out.log | sh",
            "grep x out.log | grep y another.log | tail -20", logQuery + " > result",
            logQuery + "; echo extra", logQuery + "\nwhoami", logQuery + " && id",
            "df \"/tmp/$(id)\"", "grep \"$(id)\" out.log | tail -6", "awk '{print $1}' out.log"
        ] {
            let execution = try AIToolExecution(proposal(text), directory: "/tmp", mode: .readOnly)
            XCTAssertTrue(execution.requiresConfirmation, text)
            XCTAssertEqual(execution.displayCommand, text)
        }
    }

    func testTrustDoesNotBypassToolSchemaCommandAndRootValidation() throws {
        for call in [
            AIToolCall(id: "unknown", name: "exec", arguments: "{}"),
            .init(id: "extra", name: "get_disk_usage", arguments: #"{"command":"pwd"}"#),
            .init(id: "missing", name: "propose_command", arguments: #"{"command":"pwd"}"#),
            .init(id: "readonly", name: "run_readonly_command", arguments: #"{"command":"touch file"}"#),
            try proposal("echo\u{1b}x")
        ] {
            XCTAssertThrowsError(try AIToolExecution(call, directory: "/tmp", mode: .trusted))
        }
        XCTAssertThrowsError(try AIToolExecution(proposal("pwd"), directory: "/tmp/.ssh", mode: .trusted))
    }

    func testBoundedFilterSearchesTheWholeLogAndRejectsSymlinks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ai-log ' " + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let physical = try XCTUnwrap(realpath(folder.path, nil))
        defer { free(physical) }
        let root = String(cString: physical)
        let log = folder.appendingPathComponent("out.log")
        let lines = (1...8).map { "SDK v\($0)" }
        let source = lines.joined(separator: "\n") + "\n" + String(repeating: "skip\n", count: 8000)
        try source.write(to: log, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.log"), withDestinationURL: log)
        func run(_ text: String, expected: Int32) throws -> String {
            let execution = try AIToolExecution(proposal(text), directory: root, mode: .readOnly)
            guard execution.isReadOnly, !execution.requiresConfirmation else { throw AIError.invalidCommand }
            XCTAssertEqual(execution.displayCommand, text)
            XCTAssertFalse(execution.command.contains(text))
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", execution.command]
            process.standardOutput = pipe; process.standardError = pipe
            try process.run()
            let result = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, expected, result)
            return result
        }
        XCTAssertEqual(try run(logQuery, expected: 0), lines.suffix(6).joined(separator: "\n") + "\n")
        XCTAssertEqual(try run("grep -i sdk out.log | grep -E 'v[2-4]' | tail -n 2", expected: 0), "SDK v3\nSDK v4\n")
        XCTAssertFalse(try run("grep SDK link.log | tail -6", expected: 66).contains("SDK v"))
    }
}
