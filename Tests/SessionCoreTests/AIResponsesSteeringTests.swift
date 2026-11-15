import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SessionCore

@MainActor
private final class FixtureWebSocket: AIWebSocketConnection {
    var sent: [[String: Any]] = []
    var upgrade: URLRequest?
    private var queue: [Data] = []
    private var waiting: CheckedContinuation<Data, Error>?
    private(set) var closed = false
    func send(_ data: Data) async throws { sent.append(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])) }
    func receive() async throws -> Data {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { throw CancellationError() }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }
    func emit(_ value: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: value)
        if let waiting { self.waiting = nil; waiting.resume(returning: data) } else { queue.append(data) }
    }
    func created(_ id: String) throws { try emit(["type": "response.created", "response": ["id": id]]) }
    func delta(_ id: String, _ text: String) throws { try emit(["type": "response.output_text.delta", "response_id": id, "delta": text]) }
    func completed(_ id: String, text: String, steered: Bool = false) throws {
        try emit(["type": steered ? "response.incomplete" : "response.completed", "response": ["id": id, "status": steered ? "incomplete" : "completed",
                  "incomplete_details": ["reason": steered ? "steered" : ""], "output": text.isEmpty ? [] : [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]]])
    }
    func close() { closed = true; waiting?.resume(throwing: CancellationError()); waiting = nil }
}

@MainActor
final class AIResponsesSteeringTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(3)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }
    private func request(tools: [AIToolDefinition] = []) throws -> URLRequest {
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        return try AIWireProtocol.request(provider: provider, credentials: .init(apiKey: "fixture-key"), messages: [.init(role: .user, text: "original")], system: "instructions", tools: tools)
    }
    func testSteeringWaitsForSuccessorAndDoesNotCreateOrRepeatInput() async throws {
        let socket = FixtureWebSocket()
        let session = AIResponsesWebSocket { request in socket.upgrade = request; return socket }
        defer { session.close() }
        var received: [AIStreamEvent] = [], acknowledged = false, finished = false
        let generation = Task { for try await event in session.stream(request: try request()) { received.append(event) }; finished = true }
        try await wait { socket.sent.count == 1 }; try socket.created("r1"); try socket.delta("r1", "原回答")
        try await wait { session.canSteer }
        let steering = Task { try await session.steer("新的想法", onAccepted: { acknowledged = true }) }
        try await wait { socket.sent.count == 2 }
        XCTAssertEqual(socket.sent[1]["type"] as? String, "response.steer"); XCTAssertEqual(socket.sent[1]["previous_response_id"] as? String, "r1")
        XCTAssertNil(socket.sent[0]["stream"]); XCTAssertEqual(socket.sent[0]["store"] as? Bool, false)
        XCTAssertEqual(socket.upgrade?.url?.scheme, "wss"); XCTAssertEqual(socket.upgrade?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
        XCTAssertNil(socket.upgrade?.httpBody)
        try socket.emit(["type": "response.steer.accepted", "steer": ["id": "s1", "previous_response_id": "r1"]])
        try await wait { acknowledged }; XCTAssertFalse(finished)
        try socket.completed("r1", text: "原回答", steered: true)
        try await Task.sleep(for: .milliseconds(20)); XCTAssertFalse(finished)
        try socket.created("r2"); try socket.delta("r1", "过时的片段"); try socket.delta("r2", "新回答"); try socket.completed("r2", text: "新回答")
        try await steering.value; try await generation.value
        XCTAssertTrue(finished); XCTAssertEqual(socket.sent.count, 2)
        XCTAssertEqual(received.filter { $0 == .continuation }.count, 1)
        XCTAssertEqual(received.compactMap { if case .text(let text) = $0 { text } else { nil } }, ["原回答", "新回答"])
        XCTAssertEqual(received.last, .finished(.stop))
    }
    func testAcceptedSteeringSurvivesToolBoundaryAndOnlyReceiptsAreSubmitted() async throws {
        let socket = FixtureWebSocket(), session = AIResponsesWebSocket { _ in socket }
        defer { session.close() }
        var turn: AIToolTurn?, ack = false
        let first = Task { for try await event in session.stream(request: try request(tools: AIToolPolicy.definitions)) { if case .toolTurn(let value) = event { turn = value } } }
        try await wait { socket.sent.count == 1 }; try socket.created("r1"); try await wait { session.canSteer }
        let steering = Task { try await session.steer("只看数据盘", onAccepted: { ack = true }) }
        try await wait { socket.sent.count == 2 }
        try socket.emit(["type": "response.steer.accepted", "steer": ["id": "s1"]])
        try socket.emit(["type": "response.completed", "response": ["id": "r1", "status": "completed", "output": [["type": "reasoning", "encrypted_content": "opaque"], ["type": "function_call", "call_id": "c1", "name": "get_disk_usage", "arguments": "{}"]]]])
        try await first.value; XCTAssertTrue(ack)
        let call = try XCTUnwrap(turn?.calls.first)
        let second = Task { for try await _ in session.stream(request: try request(tools: AIToolPolicy.definitions), results: [.init(call: call, output: "Actual receipt")]) {} }
        try await wait { socket.sent.count == 3 }
        let body = socket.sent[2], input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(body["previous_response_id"] as? String, "r1"); XCTAssertEqual(input.count, 1)
        XCTAssertEqual(input[0]["call_id"] as? String, "c1"); XCTAssertEqual(input[0]["output"] as? String, "Actual receipt")
        XCTAssertNotNil(body["tools"]); XCTAssertEqual(body["instructions"] as? String, "instructions")
        try socket.emit(["type": "response.steer.pending", "required_input": [["call_id": "c1"]]])
        try socket.created("r2"); try socket.completed("r2", text: "实际结果")
        try await steering.value; try await second.value
        XCTAssertEqual(socket.sent.filter { $0["type"] as? String == "response.steer" }.count, 1)
    }
    func testExplicitUnsupportedAndConnectionFailureHaveDifferentRetrySemantics() async throws {
        for unsupported in [true, false] {
            let socket = FixtureWebSocket(), session = AIResponsesWebSocket { _ in socket }
            let generation = Task { for try await _ in session.stream(request: try request()) {} }
            try await wait { socket.sent.count == 1 }; try socket.created("r1"); try await wait { session.canSteer }
            let steering = Task { try await session.steer("补充", onAccepted: {}) }
            try await wait { socket.sent.count == 2 }
            if unsupported { try socket.emit(["type": "response.steer.failed", "error": ["code": "steering_not_supported"]]) }
            else { socket.close() }
            do { try await steering.value; XCTFail("Unconfirmed steering cannot succeed") }
            catch { XCTAssertEqual(error as? AISteeringError, unsupported ? .unsupported : .uncertain) }
            session.close(); _ = try? await generation.value
        }
    }
    func testOnlyOfficialSupportedConfigurationsUseNativeSteering() async {
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        XCTAssertTrue(AIResponsesWebSocket.supports(provider))
        provider.model = "gpt-5-mini"; XCTAssertFalse(AIResponsesWebSocket.supports(provider))
        provider.model = "gpt-6.1-terra"; provider.baseURL = "https://gateway.example/v1"; XCTAssertFalse(AIResponsesWebSocket.supports(provider))
        provider.baseURL = "https://api.openai.com/v1"; provider.streaming = false; XCTAssertFalse(AIResponsesWebSocket.supports(provider))
    }
}
