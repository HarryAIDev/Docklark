import AppKit
import XCTest
import SessionCore
@testable import Docklark

private final class SteeringTransport: AIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var streams: [AsyncThrowingStream<AIHTTPEvent, Error>.Continuation] = []
    var count: Int { lock.withLock { requests.count } }
    func body(_ index: Int) throws -> String { try lock.withLock { String(decoding: try XCTUnwrap(requests[index].httpBody), as: UTF8.self) } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        AsyncThrowingStream { stream in lock.withLock { requests.append(request); streams.append(stream) } }
    }
    func emit(_ index: Int, _ event: AIHTTPEvent) { lock.withLock { streams[index] }.yield(event) }
    func complete(_ index: Int, kind: AIProtocolKind, text: String = "补充后的结果", calls: Int = 0, write: Bool = false) throws {
        let tools: [[String: Any]] = (0..<calls).map { n in
            let name = write ? "propose_command" : "get_disk_usage"
            let args = write ? #"{"command":"touch isolated-fixture","purpose":"fixture"}"# : "{}"
            switch kind {
            case .openAIResponses: return ["type": "function_call", "call_id": "c\(n)", "name": name, "arguments": args]
            case .openAIChat, .ollama: return ["id": "c\(n)", "type": "function", "function": ["name": name, "arguments": args]]
            case .anthropic: return ["type": "tool_use", "id": "c\(n)", "name": name, "input": try! JSONSerialization.jsonObject(with: Data(args.utf8))]
            case .gemini: return ["functionCall": ["id": "c\(n)", "name": name, "args": try! JSONSerialization.jsonObject(with: Data(args.utf8))], "thoughtSignature": "fixture-signature"]
            }
        }
        let value: [String: Any]
        switch kind {
        case .openAIResponses: value = ["status": "completed", "output": calls > 0 ? tools : [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]]
        case .openAIChat: value = ["choices": [["message": ["role": "assistant", "content": calls > 0 ? "" : text, "tool_calls": tools], "finish_reason": calls > 0 ? "tool_calls" : "stop"]]]
        case .anthropic: value = ["content": calls > 0 ? tools : [["type": "text", "text": text]], "stop_reason": calls > 0 ? "tool_use" : "end_turn"]
        case .gemini: value = ["candidates": [["content": ["parts": calls > 0 ? tools : [["text": text]]], "finishReason": "STOP"]]]
        case .ollama: value = ["message": ["role": "assistant", "content": calls > 0 ? "" : text, "tool_calls": tools], "done": true]
        }
        emit(index, .response(status: 200, contentType: "application/json")); emit(index, .data(try JSONSerialization.data(withJSONObject: value)))
        lock.withLock { streams[index] }.finish()
    }
}

@MainActor
private final class SteeringSocket: AIWebSocketConnection {
    var sent: [[String: Any]] = []
    private var queue: [Data] = []
    private var receiver: CheckedContinuation<Data, Error>?
    private var closed = false
    func send(_ data: Data) async throws { sent.append(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])) }
    func receive() async throws -> Data {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { throw CancellationError() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    func emit(_ value: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: value)
        if let receiver { self.receiver = nil; receiver.resume(returning: data) } else { queue.append(data) }
    }
    func created(_ id: String) throws { try emit(["type":"response.created", "response":["id":id]]) }
    func delta(_ id: String, _ text: String) throws { try emit(["type":"response.output_text.delta", "response_id":id, "delta":text]) }
    func complete(_ id: String, _ text: String, steered: Bool = false) throws {
        try emit(["type":steered ? "response.incomplete" : "response.completed", "response":["id":id, "status":steered ? "incomplete" : "completed",
                  "incomplete_details":["reason":steered ? "steered" : ""], "output":[["type":"message", "content":[["type":"output_text", "text":text]]]]]])
    }
    func close() { closed = true; receiver?.resume(throwing: CancellationError()); receiver = nil }
}

@MainActor
final class AISteeringTests: XCTestCase {
    private func fixture(_ kind: AIProtocolKind = .openAIChat, transport: SteeringTransport, socket: SteeringSocket? = nil) async throws -> AIAssistantModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-steering-" + UUID().uuidString)
        let store = AIStore(directory: root, vault: TestAIVault())
        var provider = AIProviderConfiguration(kind: kind); provider.model = socket == nil ? "fixture" : "gpt-6.1-terra"; provider.streaming = socket != nil
        try await store.save(provider, credentials: .init(apiKey: "fixture-private-key"), makeDefault: true)
        let factory: AIResponsesWebSocket.Factory?
        if let socket { factory = { _ in socket } } else { factory = nil }
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport), webSocketFactory: factory)
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture-server")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "fixture", context: "")); try model.confirmDirectory("/fixture")
        addTeardownBlock { @MainActor in model.stopAll(); await model.flush(); try? FileManager.default.removeItem(at: root) }
        return model
    }
    private func wait(file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard predicate() else {
            XCTFail("Timed out waiting for the assistant", file: file, line: line)
            throw AIError.incompleteResponse
        }
    }
    func testAllFiveProtocolsAcceptMultipleUpdatesAndIgnoreCancelledReply() async throws {
        for kind in AIProtocolKind.allCases {
            let transport = SteeringTransport(), model = try await fixture(kind, transport: transport)
            XCTAssertTrue(model.send("原始问题")); try await wait { transport.count == 1 }
            XCTAssertTrue(model.send("补充A：只看数据盘")); XCTAssertTrue(model.send("补充B：使用表格"))
            try await wait { transport.count == 2 }
            let request = try transport.body(1)
            XCTAssertTrue(request.contains("原始问题")); XCTAssertTrue(request.contains("补充A")); XCTAssertTrue(request.contains("补充B"))
            XCTAssertLessThan(try XCTUnwrap(request.range(of: "补充A")?.lowerBound), try XCTUnwrap(request.range(of: "补充B")?.lowerBound))
            try transport.complete(0, kind: kind, text: "过时的回答")
            try transport.complete(1, kind: kind)
            try await wait { !model.isGenerating }
            XCTAssertEqual(model.active?.messages.last?.text, "补充后的结果", kind.rawValue)
            XCTAssertFalse(model.active?.messages.contains { $0.text == "过时的回答" } == true)
            XCTAssertEqual(model.active?.messages.compactMap(\.delivery), [.sent, .sent])
        }
    }
    func testPartialTextAndRedactedUpdateArePreservedInTheContinuation() async throws {
        for kind in AIProtocolKind.allCases {
            let transport = SteeringTransport(), model = try await fixture(kind, transport: transport)
            XCTAssertTrue(model.send("检查挂载点")); try await wait { transport.count == 1 }
            let value: [String: Any]
            switch kind {
            case .openAIChat: value = ["choices":[["delta":["content":"已读取部分结果"]]]]
            case .openAIResponses: value = ["type":"response.output_text.delta", "delta":"已读取部分结果"]
            case .anthropic: value = ["type":"content_block_delta", "index":0, "delta":["type":"text_delta", "text":"已读取部分结果"]]
            case .gemini: value = ["candidates":[["content":["parts":[["text":"已读取部分结果"]]]]]]
            case .ollama: value = ["message":["content":"已读取部分结果"], "done":false]
            }
            transport.emit(0, .response(status: 200, contentType: kind == .ollama ? "application/x-ndjson" : "text/event-stream"))
            let json = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
            transport.emit(0, .data(Data((kind == .ollama ? json + "\n" : "data: " + json + "\n\n").utf8)))
            try await wait { model.active?.messages.last?.text == "已读取部分结果" }
            XCTAssertTrue(model.send("还要注意 fixture-private-key")); try await wait { transport.count == 2 }
            let request = try transport.body(1)
            XCTAssertTrue(request.contains("已读取部分结果")); XCTAssertTrue(request.contains("[REDACTED]")); XCTAssertFalse(request.contains("fixture-private-key"))
            XCTAssertTrue(model.active?.messages.contains { $0.text == "已读取部分结果" && $0.endedForSteering == true } == true)
            try transport.complete(1, kind: kind); try await wait { !model.isGenerating }
        }
    }
    func testUpdateWaitsForTheRunningCommandAndCancelsTheRestOfEachProtocolBatch() async throws {
        for kind in AIProtocolKind.allCases {
            let transport = SteeringTransport(), model = try await fixture(kind, transport: transport)
            var started = false, release = false, cancelled = false, executions = 0
            model.toolExecutor = { execution, target in
                let call = execution.call, root = execution.directory
                XCTAssertEqual(target.endpoint, "fixture-server"); XCTAssertEqual(root, "/fixture")
                executions += 1; started = true
                do { while !release { try await Task.sleep(for: .milliseconds(5)) } }
                catch { cancelled = true; throw error }
                return .init(name: call.name, command: "df -Pk", directory: root, state: "完成 · exit 0", output: "ACTUAL_DISK_RECEIPT")
            }
            XCTAssertTrue(model.send("查询磁盘")); try await wait { transport.count == 1 }
            try transport.complete(0, kind: kind, calls: 3); try await wait { started }
            XCTAssertTrue(model.send("LATEST_SCOPE：只分析数据盘"))
            try await Task.sleep(for: .milliseconds(30)); XCTAssertEqual(transport.count, 1); XCTAssertFalse(cancelled)
            release = true; try await wait { transport.count == 2 }
            XCTAssertEqual(executions, 1); XCTAssertFalse(cancelled)
            let request = try transport.body(1)
            XCTAssertTrue(request.contains("ACTUAL_DISK_RECEIPT")); XCTAssertTrue(request.contains("Cancelled before execution"))
            XCTAssertLessThan(try XCTUnwrap(request.range(of: "ACTUAL_DISK_RECEIPT")?.lowerBound), try XCTUnwrap(request.range(of: "LATEST_SCOPE")?.lowerBound))
            if kind == .gemini { XCTAssertTrue(request.contains("fixture-signature")) }
            XCTAssertEqual(model.active?.messages.filter { $0.toolRecord?.state == "已取消 · 未执行" }.count, 2)
            try transport.complete(1, kind: kind); try await wait { !model.isGenerating }
        }
    }
    func testWriteCannotBeReplayedAfterUserUpdate() async throws {
        let transport = SteeringTransport(), model = try await fixture(transport: transport)
        var writes = 0
        model.toolExecutor = { execution, _ in writes += 1; return .init(name: execution.call.name, command: "touch isolated-fixture", directory: execution.directory, state: "完成 · exit 0", output: "WRITE_ALREADY_DONE") }
        XCTAssertTrue(model.send("执行测试修改")); try await wait { transport.count == 1 }
        try transport.complete(0, kind: .openAIChat, calls: 1, write: true); try await wait { transport.count == 2 }
        XCTAssertTrue(model.send("继续核验")); try await wait { transport.count == 3 }
        XCTAssertTrue(try transport.body(2).contains("WRITE_ALREADY_DONE"))
        try transport.complete(2, kind: .openAIChat, calls: 1, write: true); try await wait { !model.isGenerating }
        XCTAssertEqual(writes, 1); XCTAssertTrue(model.notice.contains("重复执行"))
        XCTAssertEqual(model.active?.messages.last?.toolRecord?.state, "已取消 · 未执行")
        XCTAssertFalse(model.active?.messages.contains { $0.status == .streaming } == true)
    }
    func testStopCancelsQueuedInputAndRestoredHistoryDoesNotAutomaticallySendIt() async throws {
        let transport = SteeringTransport(), model = try await fixture(transport: transport)
        var running = false
        model.toolExecutor = { _, _ in running = true; try await Task.sleep(for: .seconds(10)); throw CancellationError() }
        XCTAssertTrue(model.send("查询")); try await wait { transport.count == 1 }
        try transport.complete(0, kind: .openAIChat, calls: 2); try await wait { running }
        XCTAssertTrue(model.send("尚未提交的补充"))
        let snapshot = try XCTUnwrap(model.active)
        try await model.store.history.save(snapshot)
        let restored = try await model.store.history.load(snapshot.id)
        XCTAssertEqual(restored.messages.last?.delivery, .failed)
        model.stop(); XCTAssertFalse(model.isGenerating)
        XCTAssertEqual(model.active?.messages.last?.delivery, .cancelled)
        try await Task.sleep(for: .milliseconds(30)); XCTAssertEqual(transport.count, 1)
    }
    func testNativeWebSocketUpdateContinuesWithoutASecondCreateOrHTTPFallback() async throws {
        let transport = SteeringTransport(), socket = SteeringSocket()
        let model = try await fixture(.openAIResponses, transport: transport, socket: socket)
        XCTAssertTrue(model.send("检查磁盘")); try await wait { socket.sent.count == 1 }
        try socket.created("r1"); try socket.delta("r1", "原来的回答")
        try await wait { model.active?.messages.last?.text == "原来的回答" }
        XCTAssertTrue(model.send("只看数据盘")); try await wait { socket.sent.count == 2 }
        try socket.emit(["type":"response.steer.accepted", "steer":["id":"s1"]])
        try socket.complete("r1", "原来的回答", steered: true)
        try socket.created("r2"); try socket.delta("r2", "只分析数据盘的结果"); try socket.complete("r2", "只分析数据盘的结果")
        try await wait { !model.isGenerating }
        XCTAssertEqual(model.active?.messages.last?.text, "只分析数据盘的结果")
        XCTAssertEqual(model.active?.messages.compactMap(\.delivery), [.sent])
        XCTAssertEqual(socket.sent.count, 2); XCTAssertEqual(transport.count, 0)
    }
    func testRejectedToolContinuationUsesCompletedReceiptsExactlyOnce() async throws {
        let transport = SteeringTransport(), socket = SteeringSocket()
        let model = try await fixture(.openAIResponses, transport: transport, socket: socket)
        var executed: [String] = []
        model.followTerminalDirectory()
        model.directoryResolver = { _ in
            .init(directory: "/fixture/conf.d", hostname: "fixture", username: "demo", process: "sh", pid: 42, tty: 1)
        }
        model.toolExecutor = { execution, _ in
            let call = execution.call, directory = execution.directory
            XCTAssertEqual(directory, "/fixture/conf.d")
            executed.append(call.id)
            return .init(name: call.name, command: "", directory: directory, state: "完成", output: "example.conf")
        }
        XCTAssertTrue(model.send("列出配置文件"))
        try await wait { socket.sent.count == 1 }
        try socket.created("r1")
        let items: [[String: Any]] = [
            ["type": "reasoning", "id": "rs1", "encrypted_content": "opaque-fixture"],
            ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "我先列目录。"]]],
            ["type": "function_call", "call_id": "list1", "name": "list_directory", "arguments": #"{"path":"."}"#]
        ]
        try socket.emit(["type": "response.completed", "response": ["id": "r1", "status": "completed", "output": items]])
        try await wait { socket.sent.count == 2 }
        XCTAssertEqual(socket.sent[1]["previous_response_id"] as? String, "r1")
        try socket.emit(["type": "error", "status": 400, "error": ["code": "previous_response_not_found"]])
        try await wait { transport.count == 1 || !model.isGenerating }
        guard transport.count == 1 else { return XCTFail("The rejected continuation must be rebuilt from its timeline") }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try transport.body(0).utf8)) as? [String: Any])
        XCTAssertNil(body["previous_response_id"])
        XCTAssertEqual(body["store"] as? Bool, false)
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertTrue((input.first?["content"] as? String)?.hasPrefix("列出配置文件") == true)
        XCTAssertEqual(input.compactMap { $0["type"] as? String }, ["reasoning", "message", "function_call", "function_call_output"])
        XCTAssertEqual(input.first { $0["type"] as? String == "reasoning" }?["encrypted_content"] as? String, "opaque-fixture")
        XCTAssertEqual(input.last?["call_id"] as? String, "list1")
        XCTAssertTrue((input.last?["output"] as? String)?.contains("example.conf") == true)
        try transport.complete(0, kind: .openAIResponses, text: "目录中有 example.conf。")
        try await wait { !model.isGenerating }
        XCTAssertEqual(executed, ["list1"])
        XCTAssertEqual(model.active?.messages.compactMap { $0.toolRecord?.name }, ["get_terminal_context", "list_directory"])
        XCTAssertEqual(model.active?.messages.last?.text, "目录中有 example.conf。")
        XCTAssertFalse(model.active?.messages.contains { $0.status != .complete } ?? true)
    }
    func testProviderFailureAfterOutputKeepsThePartialAnswerAndDoesNotReplay() async throws {
        let transport = SteeringTransport(), socket = SteeringSocket()
        let model = try await fixture(.openAIResponses, transport: transport, socket: socket)
        XCTAssertTrue(model.send("查询")); try await wait { socket.sent.count == 1 }
        try socket.created("r1")
        try socket.emit(["type": "response.output_text.delta", "item_id": "msg1", "delta": "已有说明"])
        try socket.emit(["type": "response.failed", "response": ["id": "r1", "status": "failed",
                        "error": ["code": "server_error", "message": "private-provider-detail"]]])
        try await wait { !model.isGenerating }
        XCTAssertEqual(transport.count, 0)
        XCTAssertEqual(model.active?.messages.last?.status, .failed)
        XCTAssertEqual(model.active?.messages.last?.text, "已有说明")
        XCTAssertTrue(model.notice.contains("server_error"))
        XCTAssertFalse(model.notice.contains("private-provider-detail"))
    }
    func testRateLimitBeforeResponseCreationDoesNotResubmitTheQuestion() async throws {
        let transport = SteeringTransport(), socket = SteeringSocket()
        let model = try await fixture(.openAIResponses, transport: transport, socket: socket)
        XCTAssertTrue(model.send("查询")); try await wait { socket.sent.count == 1 }
        try socket.emit(["type": "error", "status": 429, "error": ["code": "rate_limit_exceeded"]])
        try await wait { !model.isGenerating || transport.count > 0 }
        XCTAssertFalse(model.isGenerating)
        XCTAssertEqual(transport.count, 0)
        XCTAssertTrue(model.notice.contains("rate_limit_exceeded"))
    }
    func testOversizedFollowUpBatchCanReplanUsingTheExistingResults() async throws {
        let transport = SteeringTransport(), model = try await fixture(.openAIResponses, transport: transport)
        var executions = 0
        model.toolExecutor = { execution, _ in
            let call = execution.call, directory = execution.directory
            executions += 1
            return .init(name: call.name, command: "", directory: directory, state: "完成", output: "FIRST_RECEIPT")
        }
        XCTAssertTrue(model.send("汇总多个文件")); try await wait { transport.count == 1 }
        try transport.complete(0, kind: .openAIResponses, calls: 1)
        try await wait { transport.count == 2 }
        try transport.complete(1, kind: .openAIResponses, calls: AIToolPolicy.maximumCalls + 1)
        try await wait { transport.count == 3 || !model.isGenerating }
        guard transport.count == 3 else { return XCTFail("Expected a smaller plan with the first receipt") }
        XCTAssertEqual(executions, 1)
        XCTAssertTrue(try transport.body(2).contains("FIRST_RECEIPT"))
        try transport.complete(2, kind: .openAIResponses, calls: 2)
        try await wait { transport.count == 4 }
        try transport.complete(3, kind: .openAIResponses, text: "汇总完成")
        try await wait { !model.isGenerating }
        XCTAssertEqual(executions, 3)
        XCTAssertEqual(model.active?.messages.last?.text, "汇总完成")
    }
    func testRepeatedPlanOverRemainingBudgetStopsWithoutExecutingTheBatch() async throws {
        let transport = SteeringTransport(), model = try await fixture(.openAIResponses, transport: transport)
        var executions = 0
        model.toolExecutor = { execution, _ in
            let call = execution.call, directory = execution.directory
            executions += 1
            return .init(name: call.name, command: "", directory: directory, state: "完成")
        }
        let limit = AIToolPolicy.maximumCalls
        XCTAssertTrue(model.send("汇总多个文件")); try await wait { transport.count == 1 }
        try transport.complete(0, kind: .openAIResponses, calls: 1)
        for request in 1...2 {
            try await wait { transport.count > request || !model.isGenerating }
            guard transport.count > request else { return XCTFail("Expected the next planning request") }
            XCTAssertTrue(try transport.body(request).contains("Tool calls remaining for this task: \(limit - 1)"))
            try transport.complete(request, kind: .openAIResponses, calls: limit)
        }
        try await wait { !model.isGenerating || transport.count > 3 }
        XCTAssertEqual(transport.count, 3)
        XCTAssertEqual(executions, 1)
        XCTAssertTrue(model.notice.contains(AIError.toolCallLimit(requested: limit, remaining: limit - 1).localizedDescription))
    }
    func testExplicitNativeRejectionFallsBackButUncertainDeliveryDoesNotReplay() async throws {
        for unsupported in [true, false] {
            let transport = SteeringTransport(), socket = SteeringSocket()
            let model = try await fixture(.openAIResponses, transport: transport, socket: socket)
            XCTAssertTrue(model.send("查询")); try await wait { socket.sent.count == 1 }
            try socket.created("r1"); try socket.delta("r1", "部分结果")
            try await wait { model.active?.messages.last?.text == "部分结果" }
            XCTAssertTrue(model.send("UPDATE_SCOPE")); try await wait { socket.sent.count == 2 }
            if unsupported { try socket.emit(["type":"response.steer.failed", "error":["code":"steering_not_supported"]]) }
            else { socket.close() }
            if unsupported {
                try await wait { transport.count == 1 }
                XCTAssertTrue(try transport.body(0).contains("UPDATE_SCOPE")); XCTAssertTrue(try transport.body(0).contains("部分结果"))
                try transport.complete(0, kind: .openAIResponses)
            }
            try await wait { !model.isGenerating }
            XCTAssertEqual(transport.count, unsupported ? 1 : 0)
            XCTAssertEqual(model.active?.messages.compactMap(\.delivery), [unsupported ? .sent : .failed])
        }
    }
    func testNativeUpdateCancelsUnstartedToolBatchAndReturnsAllRequiredReceipts() async throws {
        let transport = SteeringTransport(), socket = SteeringSocket()
        let model = try await fixture(.openAIResponses, transport: transport, socket: socket)
        var executions = 0
        model.toolExecutor = { _, _ in executions += 1; throw AIError.invalidCommand }
        XCTAssertTrue(model.send("检查磁盘")); try await wait { socket.sent.count == 1 }
        try socket.created("r1"); try socket.delta("r1", "准备查询")
        try await wait { model.active?.messages.last?.text == "准备查询" }
        XCTAssertTrue(model.send("改成仅给建议")); try await wait { socket.sent.count == 2 }
        try socket.emit(["type":"response.steer.accepted", "steer":["id":"s1"]])
        let calls: [[String: Any]] = (0..<2).map { ["type":"function_call", "call_id":"c\($0)", "name":"get_disk_usage", "arguments":"{}"] }
        try socket.emit(["type":"response.completed", "response":["id":"r1", "status":"completed", "output":calls]])
        try await wait { socket.sent.count == 3 }
        let input = try XCTUnwrap(socket.sent[2]["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 2); XCTAssertEqual(executions, 0)
        XCTAssertTrue(input.allSatisfy { ($0["output"] as? String)?.contains("Cancelled before execution") == true })
        try socket.created("r2"); try socket.complete("r2", "更新后的建议")
        try await wait { !model.isGenerating }
        XCTAssertEqual(model.active?.messages.last?.text, "更新后的建议")
        XCTAssertEqual(model.active?.messages.compactMap(\.delivery), [.sent])
    }
    func testUpdateStaysBoundToItsConversationWhenSwitchingTerminals() async throws {
        let transport = SteeringTransport(), model = try await fixture(transport: transport)
        let original = try XCTUnwrap(model.activeID)
        XCTAssertTrue(model.send("ORIGINAL_A")); try await wait { transport.count == 1 }
        XCTAssertTrue(model.send("UPDATE_A")); try await wait { transport.count == 2 }
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "server-B")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "B", context: ""))
        let other = model.activeID
        XCTAssertTrue(model.send("QUESTION_B")); try await wait { transport.count == 3 }
        XCTAssertFalse(try transport.body(2).contains("UPDATE_A"))
        try transport.complete(1, kind: .openAIChat, text: "RESULT_A")
        try transport.complete(2, kind: .openAIChat, text: "RESULT_B")
        try await wait { model.conversations[original]?.messages.last?.text == "RESULT_A" && !model.isGenerating }
        XCTAssertEqual(model.activeID, other); XCTAssertEqual(model.active?.messages.last?.text, "RESULT_B")
        XCTAssertEqual(model.conversations[original]?.messages.last?.target?.endpoint, "fixture-server")
    }
    func testNewAttachmentIsRejectedWhileTextDraftCanStillBeSubmitted() async throws {
        let transport = SteeringTransport(), model = try await fixture(transport: transport)
        XCTAssertTrue(model.send("查询")); try await wait { transport.count == 1 }
        XCTAssertFalse(model.send("补充", attachment: "new terminal text"))
        XCTAssertTrue(model.notice.contains("附件")); XCTAssertEqual(model.active?.messages.filter { $0.role == .user }.count, 1)
        XCTAssertTrue(model.send("补充")); try await wait { transport.count == 2 }
        model.stop()
    }
}
