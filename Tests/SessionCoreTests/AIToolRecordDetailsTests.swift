import Foundation
import XCTest
@testable import SessionCore

final class AIToolRecordDetailsTests: XCTestCase {
    func testLegacyReceiptDecodesWithoutInventingArgumentsOrExecution() throws {
        let old = AIToolRecord(name: "get_disk_usage", command: "df -Pk", directory: "/root", state: "完成", output: "disk")
        let data = try JSONEncoder().encode(old)
        let restored = try JSONDecoder().decode(AIToolRecord.self, from: data)
        XCTAssertNil(restored.arguments); XCTAssertNil(restored.exitCode); XCTAssertNil(restored.executedCommand)
        let parameters = try json(restored.parametersJSON(target: nil))
        XCTAssertEqual(parameters["argumentsRecorded"] as? Bool, false)
        XCTAssertNil(parameters["executedCommand"])
    }
    func testCompletedReceiptRoundTripsActualTargetCommandAndResult() throws {
        let call = AIToolCall(id: "call-1", name: "run_readonly_command", arguments: #"{"command":"pwd"}"#)
        var receipt = AIToolRecord(name: call.name, command: "pwd", directory: "/tmp", state: "完成", output: "/tmp\n").recording(call)
        receipt.actualTarget = "fixture@host"; receipt.executedCommand = "cd '/tmp' || exit 66\npwd"
        receipt.exitCode = 0; receipt.startedAt = Date(timeIntervalSince1970: 100); receipt.finishedAt = Date(timeIntervalSince1970: 101.25); receipt.outputTruncated = false
        let restored = try JSONDecoder().decode(AIToolRecord.self, from: JSONEncoder().encode(receipt))
        XCTAssertEqual(restored, receipt); XCTAssertEqual(restored.duration, 1.25)
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "bastion:22")
        let value = try json(restored.parametersJSON(target: target))
        XCTAssertEqual(value["sessionId"] as? String, target.sessionID.uuidString)
        XCTAssertEqual(restored.actualTarget, "fixture@host")
        XCTAssertEqual(value["executedCommand"] as? String, receipt.executedCommand)
        XCTAssertEqual(value["command"] as? String, "pwd")
        XCTAssertNil(value["connectionGeneration"])
    }
    func testSystemQueryHeaderShowsActualQueryWithoutKnownEnvironmentPreamble() {
        let query = "df -Pk\nprintf 'done\\n'"
        let record = AIToolRecord(name: "get_disk_usage", command: AIToolPolicy.environmentPrefix + query, directory: "/", state: "等待执行")
        XCTAssertEqual(record.commandTitle, "$ df -Pk printf 'done\\n'")
        XCTAssertEqual(record.command, AIToolPolicy.environmentPrefix + query)
        let context = AIToolRecord(name: "get_terminal_context", command: "读取当前终端工作目录", directory: "自动定位", state: "执行中")
        XCTAssertEqual(context.commandTitle, "get_terminal_context")
    }
    func testParametersPreserveQuotesTabsNewlinesAndUnicode() throws {
        let command = "printf '%s\\n' \"中文\"\n\tuname -s"
        let call = AIToolCall(id: "call", name: "run_readonly_command", arguments: String(decoding: try JSONSerialization.data(withJSONObject: ["command": command]), as: UTF8.self))
        let record = AIToolRecord(name: call.name, command: command, directory: "/tmp", state: "等待执行").recording(call)
        let value = try json(record.parametersJSON(target: nil))
        XCTAssertEqual(value["command"] as? String, command)
        XCTAssertNil(value["executedCommand"]); XCTAssertNil(record.exitCode)
    }
    func testRecordingRedactsSecretsInArgumentsCommandOutputAndActualScript() throws {
        let secret = "fixture-private-credential"
        let call = AIToolCall(id: "call", name: "propose_command", arguments: #"{"command":"echo fixture-private-credential"}"#)
        var record = AIToolRecord(name: call.name, command: "", directory: "/tmp", state: "失败", output: secret)
        record.executedCommand = "echo " + secret; record.actualTarget = secret
        let safe = record.recording(call, fallbackCommand: "echo " + secret, secrets: [secret])
        let encoded = String(decoding: try JSONEncoder().encode(safe), as: UTF8.self)
        XCTAssertFalse(encoded.contains(secret)); XCTAssertFalse(safe.command.isEmpty)
        XCTAssertNotNil(try json(safe.arguments ?? ""))
    }
    func testUnknownTimingAndMissingCommandRemainUnknown() throws {
        var record = AIToolRecord(name: "unknown_tool", command: "", directory: "/", state: "失败或拒绝")
        record.startedAt = Date(); record.finishedAt = record.startedAt?.addingTimeInterval(-1)
        XCTAssertNil(record.duration); XCTAssertEqual(record.commandTitle, "unknown_tool")
        XCTAssertNil(try json(record.parametersJSON(target: nil))["command"])
    }
    private func json(_ value: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }
}
