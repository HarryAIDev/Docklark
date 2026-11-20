import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum AISteeringError: Error, Equatable { case unsupported, inactive, uncertain }

@MainActor
public protocol AIWebSocketConnection: AnyObject {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func close()
}

#if !os(Linux)
/// No cookies, disk cache, redirected credentials, or raw protocol diagnostics.
@MainActor
public final class URLSessionAIWebSocket: NSObject, AIWebSocketConnection, URLSessionTaskDelegate {
    private var session: URLSession!
    private var socket: URLSessionWebSocketTask!
    public init(request: URLRequest) {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = request.timeoutInterval
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        socket = session.webSocketTask(with: request); socket.maximumMessageSize = 4 * 1024 * 1024; socket.resume()
    }
    public func send(_ data: Data) async throws { try await socket.send(.string(String(decoding: data, as: UTF8.self))) }
    public func receive() async throws -> Data {
        switch try await socket.receive() { case .data(let data): return data; case .string(let value): return Data(value.utf8); @unknown default: throw AIError.invalidResponse }
    }
    public func close() { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                                      newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}
#endif

/// One response lane, retaining only connection-local state (`store=false`).
/// Each stream spans automatic steering continuations until text is finished or
/// a complete set of client tool calls needs receipts from the host.
@MainActor
public final class AIResponsesWebSocket {
    public typealias Factory = @MainActor (URLRequest) throws -> any AIWebSocketConnection
    private let factory: Factory
    private var socket: (any AIWebSocketConnection)?
    private var reader: Task<Void, Never>?
    private var responseID: String?
    private var awaitingContinuation = false
    private var steering: CheckedContinuation<Void, Error>?
    private var accepted: (() -> Void)?
    private var receivedBytes = 0
    private var responseActive = false
    public var onReady: (() -> Void)?
    public var hasCreatedResponse: Bool { responseID != nil }
    public var canSteer: Bool { socket != nil && responseID != nil && responseActive && !awaitingContinuation && reader != nil }
    public init(factory: @escaping Factory) { self.factory = factory }
    public func allowsHTTPFallback(after error: AIError, requestAccepted: Bool) -> Bool {
        guard !requestAccepted, !awaitingContinuation else { return false }
        switch error {
        case .service(_, "previous_response_not_found"): return hasCreatedResponse
        case .service(_, "websocket_connection_limit_reached"): return true
        case .network, .invalidResponse, .incompleteResponse: return !hasCreatedResponse
        default: return false
        }
    }
    public static func supports(_ provider: AIProviderConfiguration) -> Bool {
        guard provider.kind == .openAIResponses, provider.streaming, provider.model.lowercased().hasPrefix("gpt-6"),
              provider.endpointOverride.isEmpty, [.automatic, .bearer].contains(provider.authentication),
              let url = try? AIWireProtocol.endpoint(provider) else { return false }
        return url.scheme == "https" && url.host == "api.openai.com" && url.path == "/v1/responses" && url.query == nil
    }
    public func stream(request: URLRequest, results: [AIToolResult]? = nil, updates: [AIMessage] = []) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                guard let self else { continuation.finish(throwing: CancellationError()); return }
                do {
                    var body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:]
                    body["type"] = "response.create"; body["stream"] = nil; body["background"] = nil; body["store"] = false
                    if let results, let responseID {
                        body["previous_response_id"] = responseID
                        body["input"] = results.map { ["type": "function_call_output", "call_id": $0.call.id, "output": $0.output] } + updates.map { ["role": "user", "content": $0.requestText] }
                    }
                    if socket == nil {
                        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw AIError.invalidEndpoint }
                        parts.scheme = "wss"
                        var upgrade = request; upgrade.url = parts.url; upgrade.httpMethod = "GET"; upgrade.httpBody = nil
                        upgrade.setValue(nil, forHTTPHeaderField: "Content-Type"); upgrade.setValue(nil, forHTTPHeaderField: "Accept")
                        socket = try factory(upgrade)
                    }
                    guard let socket else { throw AIError.invalidResponse }
                    try await socket.send(JSONSerialization.data(withJSONObject: body))
                    var nextIsContinuation = awaitingContinuation
                    var currentText = ""
                    while true {
                        try Task.checkCancellation()
                        let data = try await socket.receive(); receivedBytes += data.count
                        guard data.count <= 4 * 1024 * 1024, receivedBytes <= 16 * 1024 * 1024 else { throw AIError.responseTooLarge }
                        guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any], let type = event["type"] as? String else { throw AIError.invalidResponse }
                        switch type {
                        case "response.created":
                            guard let response = event["response"] as? [String: Any], let id = response["id"] as? String else { throw AIError.invalidResponse }
                            if nextIsContinuation || awaitingContinuation {
                                continuation.yield(.continuation); awaitingContinuation = false; nextIsContinuation = false
                                steering?.resume(); steering = nil; accepted = nil
                            }
                            responseID = id; currentText = ""; responseActive = true; continuation.yield(.accepted); onReady?()
                        case "response.output_text.delta":
                            // The default lane also streams standard events carrying only an item_id.
                            if responseActive, event["response_id"] == nil || event["response_id"] as? String == responseID,
                               let text = event["delta"] as? String {
                                currentText += text; continuation.yield(.text(text))
                            }
                        case "response.steer.accepted": accepted?()
                        case "response.steer.failed":
                            let code = (event["error"] as? [String: Any])?["code"] as? String ?? ""
                            let error: AISteeringError = code == "steering_not_supported" ? .unsupported : code == "response_not_found" ? .inactive : .uncertain
                            awaitingContinuation = false; steering?.resume(throwing: error); steering = nil; accepted = nil
                        case "response.steer.pending": break // Tool receipts are supplied by the next stream.
                        case "response.completed", "response.incomplete":
                            guard let response = event["response"] as? [String: Any], response["id"] as? String == responseID else { continue }
                            let steered = (response["incomplete_details"] as? [String: Any])?["reason"] as? String == "steered"
                            responseActive = false
                            if steered, (response["output"] as? [Any] ?? []).isEmpty { nextIsContinuation = true; continue }
                            var decoder = AIResponseDecoder(kind: .openAIResponses, streaming: false, captureTools: true)
                            // Decode completed items as a whole: never execute partial arguments.
                            var value = response; value["status"] = steered ? "completed" : response["status"]
                            let first = try decoder.consume(JSONSerialization.data(withJSONObject: value))
                            let events = first + (try decoder.finish())
                            let completeText = events.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
                            if completeText.hasPrefix(currentText), completeText != currentText { continuation.yield(.text(String(completeText.dropFirst(currentText.count)))) }
                            let toolTurn = events.contains { if case .toolTurn = $0 { true } else { false } }
                            for item in events { if case .usage = item { continuation.yield(item) }; if case .toolTurn = item { continuation.yield(item) } }
                            if toolTurn {
                                continuation.yield(.finished(.toolCall)); continuation.finish(); return
                            }
                            if awaitingContinuation || steered { nextIsContinuation = true; continue }
                            for item in events { if case .finished = item { continuation.yield(item) } }
                            continuation.finish(); return
                        case "error", "response.failed", "response.error": throw AIError.serviceFailure(from: event)
                        default: break
                        }
                    }
                } catch {
                    steering?.resume(throwing: AISteeringError.uncertain); steering = nil; accepted = nil
                    if Task.isCancelled { continuation.finish(throwing: CancellationError()) }
                    else if let error = error as? URLError { continuation.finish(throwing: AIError.network(error.errorCode)) }
                    else if let error = error as? POSIXError { continuation.finish(throwing: AIError.network(Int(error.code.rawValue))) }
                    else { continuation.finish(throwing: error) }
                }
            }
            reader = task
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    public func steer(_ text: String, onAccepted: @escaping () -> Void) async throws {
        guard canSteer, let socket, let responseID else { throw AISteeringError.inactive }
        awaitingContinuation = true; accepted = onAccepted
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                steering = continuation
                Task {
                    do { try await socket.send(JSONSerialization.data(withJSONObject: ["type": "response.steer", "previous_response_id": responseID, "input": text])) }
                    catch { self.steering?.resume(throwing: AISteeringError.uncertain); self.steering = nil; self.accepted = nil }
                }
            }
        } catch { throw error }
    }
    public func close() {
        reader?.cancel(); reader = nil; socket?.close(); socket = nil
        steering?.resume(throwing: CancellationError()); steering = nil; accepted = nil
        awaitingContinuation = false; onReady = nil
    }
}
