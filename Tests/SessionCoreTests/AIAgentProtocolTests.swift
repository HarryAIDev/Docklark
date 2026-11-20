import Foundation
import XCTest
@testable import SessionCore

final class AIAgentProtocolTests: XCTestCase {
    func testToolBatchLimitMatchesTaskBudgetAcrossProtocols() throws {
        for kind in AIProtocolKind.allCases {
            for count in [9, AIToolPolicy.maximumCalls, AIToolPolicy.maximumCalls + 1] {
                let calls: [[String: Any]] = (0..<count).map { index in
                    switch kind {
                    case .openAIResponses: return ["type": "function_call", "call_id": "c\(index)", "name": "get_environment", "arguments": "{}"]
                    case .openAIChat, .ollama: return ["id": "c\(index)", "type": "function", "function": ["name": "get_environment", "arguments": "{}"]]
                    case .anthropic: return ["type": "tool_use", "id": "c\(index)", "name": "get_environment", "input": [:]]
                    case .gemini: return ["functionCall": ["id": "c\(index)", "name": "get_environment", "args": [:]]]
                    }
                }
                let value: [String: Any]
                switch kind {
                case .openAIResponses: value = ["status": "completed", "output": calls]
                case .openAIChat: value = ["choices": [["message": ["role": "assistant", "content": "我会进行综合查询。", "tool_calls": calls], "finish_reason": "tool_calls"]]]
                case .anthropic: value = ["content": calls, "stop_reason": "tool_use"]
                case .gemini: value = ["candidates": [["content": ["parts": calls], "finishReason": "STOP"]]]
                case .ollama: value = ["message": ["role": "assistant", "content": "", "tool_calls": calls], "done": true]
                }
                var decoder = AIResponseDecoder(kind: kind, streaming: false, captureTools: true)
                _ = try decoder.consume(JSONSerialization.data(withJSONObject: value))
                if count > AIToolPolicy.maximumCalls {
                    XCTAssertThrowsError(try decoder.finish(), kind.rawValue) {
                        XCTAssertEqual($0 as? AIError, .toolCallLimit(requested: count, remaining: AIToolPolicy.maximumCalls))
                    }
                } else {
                    let events = try decoder.finish()
                    let turn = try XCTUnwrap(events.compactMap { if case .toolTurn(let turn) = $0 { return turn }; return nil }.first)
                    XCTAssertEqual(turn.calls.count, count, kind.rawValue)
                    XCTAssertEqual(events.last, .finished(.toolCall))
                }
            }
        }
    }
    func testEveryProtocolRetainsCallsAndNativeContinuation() throws {
        let fixtures: [(AIProtocolKind, String)] = [
            (.openAIResponses, #"{"status":"completed","output":[{"type":"reasoning","id":"r","encrypted_content":"opaque"},{"type":"function_call","call_id":"c","name":"get_environment","arguments":"{}"}]}"#),
            (.openAIChat, #"{"choices":[{"message":{"role":"assistant","content":"","reasoning_content":"opaque","tool_calls":[{"id":"c","type":"function","function":{"name":"get_environment","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#),
            (.anthropic, #"{"content":[{"type":"thinking","thinking":"opaque","signature":"signature"},{"type":"tool_use","id":"c","name":"get_environment","input":{}}],"stop_reason":"tool_use"}"#),
            (.gemini, #"{"candidates":[{"content":{"parts":[{"functionCall":{"id":"c","name":"get_environment","args":{}},"thoughtSignature":"signature"}]},"finishReason":"STOP"}]}"#),
            (.ollama, #"{"message":{"role":"assistant","thinking":"opaque","content":"","tool_calls":[{"function":{"name":"get_environment","arguments":{}}}]},"done":true}"#)
        ]
        for (kind, fixture) in fixtures {
            var decoder = AIResponseDecoder(kind: kind, streaming: false, captureTools: true)
            _ = try decoder.consume(Data(fixture.utf8))
            let events = try decoder.finish()
            let turn = try XCTUnwrap(events.compactMap { if case .toolTurn(let turn) = $0 { return turn }; return nil }.first)
            XCTAssertEqual(turn.calls.count, 1, kind.rawValue); XCTAssertEqual(turn.calls[0].name, "get_environment")
            XCTAssertEqual(events.last, .finished(.toolCall))
            var provider = AIProviderConfiguration(kind: kind); provider.model = "model"
            let request = try AIWireProtocol.request(provider: provider, credentials: .init(apiKey: "fake"), messages: [.init(role: .user, text: "inspect")], system: "test", tools: AIToolPolicy.definitions,
                exchanges: [.init(turn: turn, results: [.init(call: turn.calls[0], output: "ACTUAL_OUTPUT")])])
            let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(body.contains("ACTUAL_OUTPUT")); XCTAssertTrue(body.contains("opaque") || body.contains("signature"), kind.rawValue)
            XCTAssertFalse(body.contains("temperature")); XCTAssertFalse(body.contains("reasoning_effort"))
        }
    }
    func testStreamedChatArgumentsAndAnthropicSignatures() throws {
        let chat = """
        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call","function":{"name":"read_text","arguments":"{\\\"pa"}}]}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"th\\\":\\\"x\\\"}"}}]},"finish_reason":"tool_calls"}]}

        data: [DONE]

        """
        var decoder = AIResponseDecoder(kind: .openAIChat, streaming: true, captureTools: true)
        for byte in chat.utf8 { _ = try decoder.consume(Data([byte])) }
        let events = try decoder.finish()
        guard case .toolTurn(let turn) = events.first else { return XCTFail("No complete tool turn") }
        XCTAssertEqual(try turn.calls.first?.parameters(), ["path": "x"])
        var truncated = AIResponseDecoder(kind: .openAIChat, streaming: true, captureTools: true)
        _ = try truncated.consume(Data(chat.replacingOccurrences(of: "data: [DONE]", with: "").utf8))
        XCTAssertThrowsError(try truncated.finish())
    }
    func testModelCatalogFiltersNonChatAndPreservesUnknownModels() {
        XCTAssertEqual(AIProviderConfiguration().kind, .openAIResponses)
        let models = AIModelDescriptor.conversations(["gpt-5-mini", "gpt-image-1", "whisper-1", "text-embedding-3-small", "custom", "gpt-5-mini"])
        XCTAssertEqual(models.map(\.id), ["custom", "gpt-5-mini"]); XCTAssertNil(models.first?.toolSupport)
    }
    func testLegacyHistoryDecodesAndMarkdownKeepsActionPosition() throws {
        var history = AIConversation(profileID: nil, endpoint: "host", title: "old")
        history.messages = [.init(role: .assistant, text: "A\n```sh\npwd\n```\nB\n```bash\nunfinished")]
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(history)) as? [String: Any])
        object.removeValue(forKey: "selectedModel")
        let restored = try JSONDecoder().decode(AIConversation.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(restored.selectedModel)
        XCTAssertEqual(AIMessagePart.parse(restored.messages[0].text), [.text("A"), .code(.init(language: "sh", text: "pwd")), .text("B\n```bash\nunfinished")])
    }
    func testTypedToolsRejectTraversalSecretsUnknownArgumentsAndArbitraryShell() throws {
        for path in ["../passwd", "/etc/passwd", ".ssh/id_rsa", ".env.production", "config/server.key", ".aws/credentials"] {
            let args = String(decoding: try JSONSerialization.data(withJSONObject: ["path": path]), as: UTF8.self)
            XCTAssertThrowsError(try AIToolPolicy.command(for: .init(id: "a", name: "read_text", arguments: args), root: "/tmp/test"), path)
        }
        XCTAssertThrowsError(try AIToolPolicy.command(for: .init(id: "a", name: "exec", arguments: "{}"), root: "/tmp"))
        XCTAssertThrowsError(try AIToolPolicy.command(for: .init(id: "a", name: "get_environment", arguments: #"{"command":"rm -rf /"}"#), root: "/tmp"))
        let command = try AIToolPolicy.command(for: .init(id: "a", name: "read_text", arguments: #"{"path":"x'$(touch nope)"}"#), root: "/tmp/test")
        XCTAssertTrue(command.contains("O_NOFOLLOW")); XCTAssertTrue(command.contains("O_NONBLOCK"))
        XCTAssertTrue(AIToolPolicy.boundedOutput("password=secret\nOK").contains("[REDACTED]"))
    }
    func testFileReaderRefusesSymlinkEscapeAndReadsBoundedOrdinaryText() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ai-reader-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("ordinary content\n".utf8).write(to: directory.appendingPathComponent("sample.log"))
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: directory.appendingPathComponent("sample.log"))
        for (path, expected) in [("sample.log", Int32(0)), ("link", Int32(66))] {
            let arguments = String(decoding: try JSONSerialization.data(withJSONObject: ["path": path]), as: UTF8.self)
            #if os(macOS)
            let physicalRoot = directory.path.hasPrefix("/var/") ? "/private" + directory.path : directory.path
            #else
            let physicalRoot = directory.path
            #endif
            let command = try AIToolPolicy.command(for: .init(id: "a", name: "read_text", arguments: arguments), root: physicalRoot)
            let process = Process(); let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
            process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", command]
            try process.run(); let output = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, expected, String(decoding: output, as: UTF8.self))
            if expected == 0 { XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("ordinary content")) }
        }
    }
}

extension AIAgentProtocolTests {
    func testDiskLatencyUsesCompletedOperationsAndCounterResetRequiresNewBaseline() throws {
        var first = try RemoteMetricsSample.parse(metricsFixture(uptime: "100"))
        var second = try RemoteMetricsSample.parse(metricsFixture(uptime: "105"))
        first.blockDevices = [.init(name: "sda", readBytes: 1024, writtenBytes: 2048, readOperations: 10, writeOperations: 20, readMilliseconds: 40, writeMilliseconds: 60)]
        second.blockDevices = [.init(name: "sda", readBytes: 2048, writtenBytes: 4096, readOperations: 20, writeOperations: 30, readMilliseconds: 70, writeMilliseconds: 90)]
        let activity = try XCTUnwrap(second.diskActivity(since: first)["sda"])
        XCTAssertEqual(activity.operationsPerSecond, 4); XCTAssertEqual(activity.averageMilliseconds, 3)
        XCTAssertTrue(first.diskActivity(since: second).isEmpty)
        XCTAssertEqual(first.memoryFreeKiB, 100); XCTAssertEqual(first.memoryCacheKiB, 400)
        let legacy = Data((String(decoding: metricsFixture(), as: UTF8.self) + "\nDOCKLARK_EXT_V1\nblock\tsda\t1024\t2048\nDOCKLARK_EXT_END\n").utf8)
        let sample = try RemoteMetricsSample.parse(legacy)
        XCTAssertEqual(sample.blockDevices.count, 1); XCTAssertNil(sample.blockDevices.first?.readOperations)
    }
}

extension AIAgentProtocolTests {
    func testStreamingNativeToolsKeepSignaturesAndNeverExecuteIncompleteTurns() throws {
        func sse(_ objects: [String]) -> String { objects.map { "data: " + $0 + "\n\n" }.joined() }
        let fixtures: [(AIProtocolKind, String, String)] = [
            (.openAIResponses, sse([
                #"{"type":"response.output_item.added","item":{"type":"function_call","call_id":"c","name":"get_environment"}}"#,
                #"{"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","encrypted_content":"signed"},{"type":"function_call","call_id":"c","name":"get_environment","arguments":"{}"}]}}"#]), "signed"),
            (.anthropic, sse([
                #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#,
                #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"opaque"}}"#,
                #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"signed"}}"#,
                #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"c","name":"get_environment","input":{}}}"#,
                #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{}"}}"#,
                #"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#,
                #"{"type":"message_stop"}"#]), "signed"),
            (.gemini, sse([#"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"get_environment","args":{}},"thoughtSignature":"signed"}]},"finishReason":"STOP"}]}"#]), "signed"),
            (.ollama, #"{"message":{"content":"","thinking":"signed","tool_calls":[{"function":{"name":"get_environment","arguments":{}}}]},"done":true}"# + "\n", "signed")
        ]
        for (kind, fixture, signature) in fixtures {
            var decoder = AIResponseDecoder(kind: kind, streaming: true, captureTools: true)
            var events = try decoder.consume(Data(fixture.utf8)); events += try decoder.finish()
            let turn = try XCTUnwrap(events.compactMap { if case .toolTurn(let value) = $0 { return value }; return nil }.first)
            XCTAssertEqual(turn.calls.count, 1); XCTAssertTrue(String(decoding: turn.payload, as: UTF8.self).contains(signature))
            XCTAssertEqual(events.last, .finished(.toolCall))
        }
    }
}

extension AIAgentProtocolTests {
    func testEmptyToolPreamblesAreExcludedFromNextTurnAcrossProtocols() throws {
        let messages: [AIMessage] = [
            .init(role: .user, text: "query"), .init(role: .assistant, text: ""),
            .init(role: .assistant, text: "tool receipt: completed"), .init(role: .assistant, text: "  "),
            .init(role: .user, text: "continue")
        ]
        let context = try AIContextPolicy.requestMessages(messages, system: "test", budget: 16384)
        XCTAssertEqual(context.messages.map(\.text), ["query", "tool receipt: completed", "continue"])
        for kind in AIProtocolKind.allCases {
            var provider = AIProviderConfiguration(kind: kind); provider.model = "fixture-model"
            let request = try AIWireProtocol.request(provider: provider, credentials: .init(apiKey: "fixture-key"), messages: context.messages, system: "test")
            let data = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertFalse(data.contains("\"content\":\"\""), kind.rawValue)
            XCTAssertFalse(data.contains("\"text\":\"\""), kind.rawValue)
        }
    }
}
