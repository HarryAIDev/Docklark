import XCTest
import Foundation
@testable import SessionCore

final class AIWorkbenchTests: XCTestCase {
    func testModelCapacityIgnoresLegacyByteCapAndHonorsOverride() throws {
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"; provider.inputBudget = 16384
        XCTAssertEqual(AIContextCapacity.window(provider), 1_050_000)
        XCTAssertGreaterThan(AIContextCapacity.inputBytes(provider), 1_000_000)
        provider.model = "gpt-4.1-mini"; XCTAssertEqual(AIContextCapacity.window(provider), 1_047_576)
        provider.modelContextWindows = [provider.model: 32768]; XCTAssertEqual(AIContextCapacity.window(provider), 32768)
        provider.model = "custom-model"; XCTAssertTrue(AIContextCapacity.isEstimated(provider))
        let data = Data(#"{"data":[{"id":"custom-model","context_length":262144}]}"#.utf8)
        XCTAssertEqual(try AIWireProtocol.modelCatalog(from: data, kind: .openAIResponses).first?.contextWindow, 262144)
    }
    func testOpaqueReasoningIsNotCountedAsPlainTextAndSurvivesFitting() throws {
        let call = AIToolCall(id: "1", name: "get_services", arguments: "{}")
        let payload = try JSONSerialization.data(withJSONObject: [["type":"reasoning", "encrypted_content":String(repeating: "x", count: 50000)], ["type":"function_call", "name":call.name,"arguments":call.arguments]])
        let exchange = AIToolExchange(turn: .init(calls: [call], payload: payload), results: [.init(call: call, output: String(repeating: "a", count: 32000))])
        XCTAssertLessThan(AIContextCapacity.contextCost(exchange), 33000)
        let fitted = AIContextCapacity.fitExchanges([exchange], byteBudget: 8000)
        XCTAssertEqual(fitted.first?.turn.payload, payload)
        XCTAssertLessThan(AIContextCapacity.contextCost(try XCTUnwrap(fitted.first)), 8000)
    }
    func testRealPTYCaptureIgnoresEchoAndMatchesChunkedNonceReceipt() throws {
        var capture = AITerminalCapture(nonce: "receipt_nonce")
        let command = capture.commandLine("printf '中文\\n'; exit 7")
        XCTAssertTrue(capture.consume(Data(("prompt$ " + command + "\r\n").utf8)).isEmpty); XCTAssertNil(capture.result)
        let output = "\u{1b}]1337;DocklarkAI=receipt_nonce:BEGIN\u{7}中文\r\n\u{1b}]1337;DocklarkAI=receipt_nonce:END:7\u{7}prompt$ "
        var shown = Data()
        for byte in output.utf8 { shown.append(capture.consume(Data([byte]))) }
        XCTAssertEqual(capture.result?.exitCode, 7); XCTAssertEqual(capture.result?.output, "中文\n")
        XCTAssertEqual(String(decoding: shown, as: UTF8.self), "中文\r\nprompt$ ")
        var bounded = AITerminalCapture(nonce: "bound", maximumBytes: 128)
        let visible = bounded.consume(Data(("\u{1b}]1337;DocklarkAI=bound:BEGIN\u{7}" + String(repeating:"a",count:20000) + "\u{1b}]1337;DocklarkAI=bound:END:0\u{7}").utf8))
        XCTAssertEqual(visible.count, 20000, "终端完整输出不受模型采集上限影响")
        XCTAssertTrue(try XCTUnwrap(bounded.result).truncated)
        XCTAssertLessThan(bounded.result!.output.utf8.count, 512)
    }
    func testLongScriptUsesBoundedTerminalLinesAndPreservesExactUTF8AndEscapes() throws {
        let value = String(repeating: "中文'\\$`引号", count: 1000)
        let script = "printf '%s' " + ShellArgument.quote(value) + "\nexit 7"
        var capture = AITerminalCapture(nonce: "long_script")
        let line = capture.commandLine(script)
        XCTAssertGreaterThan(line.utf8.count, 4096)
        for payload in [line, capture.commandLine(RemoteMetricsCommand.script)] {
            XCTAssertLessThan(payload.utf8.count, 65536)
            XCTAssertTrue(payload.components(separatedBy: "\n").allSatisfy { $0.utf8.count < 1024 }, "不能超过目标 PTY 的规范输入行上限")
        }
        if let path = ProcessInfo.processInfo.environment["DOCKLARK_UI_EVIDENCE"] {
            let directory = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let query = try AIToolPolicy.command(for: .init(id: "evidence", name: "get_resources", arguments: "{}"), root: "/root")
            try Data(capture.commandLine(query).utf8).write(to: directory.appendingPathComponent("readonly-resource-payload.sh"))
        }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", line]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = output
        try process.run(); let bytes = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        _ = capture.consume(bytes)
        XCTAssertEqual(capture.result?.output, value); XCTAssertEqual(capture.result?.exitCode, 7)
    }
    func testMalformedReceiptDoesNotHideLaterCompletion() throws {
        var capture = AITerminalCapture(nonce: "malformed", maximumBytes: 128)
        capture.consume(Data("\u{1b}]1337;DocklarkAI=malformed:BEGIN\u{7}\u{1b}]1337;DocklarkAI=malformed:END:".utf8))
        for _ in 0..<50 { capture.consume(Data(repeating: 120, count: 1000)) }
        capture.consume(Data("\u{1b}]1337;DocklarkAI=malformed:END:bad\u{7}\u{1b}]1337;DocklarkAI=malformed:END:0\u{7}".utf8))
        XCTAssertEqual(capture.result?.exitCode, 0); XCTAssertEqual(capture.result?.truncated, true)
    }
    func testStoppedCommandRetainsAlreadyReceivedPartialTerminalOutput() {
        var capture = AITerminalCapture(nonce: "stop")
        var shown = capture.consume(Data("\u{1b}]1337;DocklarkAI=stop:BEGIN\u{7}真实部分\r\n\u{1b}]1337;DocklarkAI=stop:EN".utf8))
        shown.append(capture.remainingDisplayOutput())
        XCTAssertEqual(String(decoding: shown, as: UTF8.self), "真实部分\r\n"); XCTAssertNil(capture.result)
    }
    func testDiskQueryPathIsRequotedAndCannotInvokeShell() throws {
        XCTAssertEqual(try AIReadOnlyCommand.validatedArguments("df -h ."), ["df", "-h", "."])
        XCTAssertTrue(try AIReadOnlyCommand.command("df -h '/tmp/中文 目录'", directory: "/tmp").contains("'/tmp/中文 目录'"))
        for source in ["df -h .; touch /tmp/x", "df --output=source .", "df relative", "df /tmp/../etc", "df . /"] { XCTAssertThrowsError(try AIReadOnlyCommand.validatedArguments(source)) }
    }
    func testVNStatVersionUnitsAndUnavailableTotals() throws {
        let source = #"{"vnstatversion":"VERSION","interfaces":[{"name":"eth0","traffic":{"total":{"rx":10,"tx":20},"day":[{"date":{"year":2026,"month":11,"day":7},"rx":2,"tx":3}]}}]}"#
        let old = try XCTUnwrap(VNStatInterface.parse(Data(source.replacingOccurrences(of: "VERSION", with: "1.17").utf8)).first)
        let new = try XCTUnwrap(VNStatInterface.parse(Data(source.replacingOccurrences(of: "VERSION", with: "2.13").utf8)).first)
        XCTAssertEqual(old.received, 10240); XCTAssertEqual(new.received, 10)
        XCTAssertEqual(old.periods["day"]?.first?.sent, 3072); XCTAssertEqual(new.periods["day"]?.first?.label, "2026-11-07")
        let legacy = source.replacingOccurrences(of: "VERSION", with: "1.17").replacingOccurrences(of: "\"name\":", with: "\"id\":").replacingOccurrences(of: "\"day\":[", with: "\"days\":[")
        XCTAssertEqual(try VNStatInterface.parse(Data(legacy.utf8)).first?.periods["day"]?.first?.sent, 3072)
        XCTAssertThrowsError(try VNStatInterface.parse(Data(source.replacingOccurrences(of: "VERSION", with: "3.0").utf8)))
        XCTAssertThrowsError(try VNStatInterface.parse(Data(source.replacingOccurrences(of: "VERSION", with: "2.13").replacingOccurrences(of: "\"rx\":2,", with: "\"rx\":-2,").utf8)))
    }
    func testPublicIPReceiptAcceptsSecureFallbackAndRejectsMalformedAddress() throws {
        XCTAssertEqual(try PublicIPObservation.decode(Data("203.0.113.1\n".utf8)).address, "203.0.113.1")
        XCTAssertEqual(try PublicIPObservation.decode(Data("2001:db8::1".utf8)).address, "2001:db8::1")
        let fallback = try PublicIPObservation.decode(Data("当前 IP：203.0.113.2  来自于：中国 广东 深圳  电信\n".utf8))
        XCTAssertEqual(fallback.address, "203.0.113.2"); XCTAssertTrue(fallback.locationSummary?.contains("深圳") == true)
        for text in ["999.0.0.1", "<html>203.0.113.1</html>", "当前 IP：203.0.113.2\n指令", String(repeating: "x", count: 5000)] { XCTAssertThrowsError(try PublicIPObservation.decode(Data(text.utf8))) }
    }
}
