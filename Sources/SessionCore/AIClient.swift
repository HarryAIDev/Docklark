import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum AIHTTPEvent: Sendable { case response(status: Int, contentType: String), data(Data) }
public protocol AIHTTPTransport: Sendable {
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error>
}

public final class URLSessionAITransport: AIHTTPTransport, @unchecked Sendable {
    private let configuration: URLSessionConfiguration
    public init(configuration: URLSessionConfiguration = .ephemeral) {
        self.configuration = configuration.copy() as! URLSessionConfiguration
        self.configuration.urlCache = nil; self.configuration.httpCookieStorage = nil
        self.configuration.httpShouldSetCookies = false
    }
    public func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(128)) { continuation in
            let operation = AIHTTPOperation(continuation)
            continuation.onTermination = { [weak operation] _ in operation?.cancel() }
            operation.start(request, configuration: configuration)
        }
    }
}

/// A serial URLSession delegate owns each request. The lock also covers cancellation from consumers.
private final class AIHTTPOperation: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<AIHTTPEvent, Error>.Continuation?
    private var session: URLSession?
    private var received = 0
    private var cancelled = false
    init(_ continuation: AsyncThrowingStream<AIHTTPEvent, Error>.Continuation) { self.continuation = continuation }
    func start(_ request: URLRequest, configuration: URLSessionConfiguration) {
        let config = configuration.copy() as! URLSessionConfiguration
        config.timeoutIntervalForRequest = request.timeoutInterval; config.timeoutIntervalForResource = request.timeoutInterval
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: request)
        lock.lock(); let cancelled = cancelled; if !cancelled { self.session = session }; lock.unlock()
        if cancelled { session.invalidateAndCancel(); return }
        task.resume()
    }
    func cancel() { lock.lock(); cancelled = true; let session = session; lock.unlock(); session?.invalidateAndCancel() }
    private func emit(_ event: AIHTTPEvent) {
        lock.lock(); let continuation = continuation; lock.unlock()
        if let continuation, case .dropped = continuation.yield(event) { end(AIError.responseTooLarge) }
    }
    private func end(_ error: Error? = nil) {
        lock.lock(); let continuation = continuation, session = session; self.continuation = nil; self.session = nil; lock.unlock()
        if let error { continuation?.finish(throwing: error) } else { continuation?.finish() }
        session?.invalidateAndCancel()
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else { completionHandler(.cancel); end(AIError.invalidResponse); return }
        emit(.response(status: response.statusCode, contentType: response.value(forHTTPHeaderField: "Content-Type") ?? ""))
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        received += data.count
        guard received <= 4 * 1024 * 1024 else { end(AIError.responseTooLarge); return }
        emit(.data(data))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error as? URLError { end(error.code == .cancelled ? CancellationError() : AIError.network(error.code.rawValue)) }
        else { end(error == nil ? nil : AIError.network(-1)) }
    }
    // Never replay keys or terminal context to a redirect destination, including custom auth headers.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

public struct AIClient: Sendable {
    private let transport: any AIHTTPTransport
    public let prefersNativeWebSocket: Bool
    public init() { transport = URLSessionAITransport(); prefersNativeWebSocket = true }
    public init(transport: any AIHTTPTransport) { self.transport = transport; prefersNativeWebSocket = false }
    public func stream(provider: AIProviderConfiguration, credentials: AICredentials, messages: [AIMessage], system: String, tools: [AIToolDefinition] = [], exchanges: [AIToolExchange] = [], timeline: [AIRequestEntry]? = nil) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try AIWireProtocol.request(provider: provider, credentials: credentials, messages: messages, system: system, tools: tools, exchanges: exchanges, timeline: timeline)
                    try Task.checkCancellation()
                    var decoder: AIResponseDecoder?
                    var failureStatus: Int?, failureBody = Data()
                    for try await event in transport.events(for: request) {
                        try Task.checkCancellation()
                        switch event {
                        case .response(let status, let contentType):
                            if !(200...299).contains(status) { failureStatus = status; continue }
                            let type = contentType.lowercased()
                            let streams = type.contains("event-stream") || type.contains("ndjson") || (provider.streaming && !type.contains("application/json"))
                            continuation.yield(.accepted)
                            decoder = AIResponseDecoder(kind: provider.kind, streaming: streams, captureTools: !tools.isEmpty)
                        case .data(let data):
                            if failureStatus != nil { failureBody.append(data.prefix(max(0, 8192 - failureBody.count))); continue }
                            guard decoder != nil else { throw AIError.invalidResponse }
                            for event in try decoder!.consume(data) { continuation.yield(event) }
                        }
                    }
                    try Task.checkCancellation()
                    if let status = failureStatus {
                        let object = (try? JSONSerialization.jsonObject(with: failureBody)) as? [String: Any]
                        let error = object?["error"] as? [String: Any]
                        let code = error?["code"] as? String ?? ""
                        if ["insufficient_quota", "unsupported_parameter", "unsupported_value", "model_not_found"].contains(code) { throw AIError.service(status, code) }
                        throw AIError.http(status)
                    }
                    guard decoder != nil else { throw AIError.invalidResponse }
                    for event in try decoder!.finish() { continuation.yield(event) }
                    continuation.finish()
                } catch is CancellationError { continuation.finish(throwing: CancellationError()) }
                catch let error as AIError { continuation.finish(throwing: error) }
                catch { continuation.finish(throwing: AIError.invalidResponse) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    public func models(provider: AIProviderConfiguration, credentials: AICredentials) async throws -> [String] {
        try await modelCatalog(provider: provider, credentials: credentials).map(\.id)
    }
    public func modelCatalog(provider: AIProviderConfiguration, credentials: AICredentials) async throws -> [AIModelDescriptor] {
        var request = try AIWireProtocol.request(provider: provider, credentials: credentials, messages: [], system: "", models: true)
        var result: [String: AIModelDescriptor] = [:], seen = Set<String>()
        for _ in 0..<100 {
            try Task.checkCancellation()
            var data = Data()
            for try await event in transport.events(for: request) {
                try Task.checkCancellation()
                switch event {
                case .response(let status, _):
                    if status == 401, provider.isGoogleCloudGemini {
                        if credentials.catalogAccessToken != nil { throw AIError.oauthUnavailable }
                        if provider.authentication == .automatic || provider.authentication == .googleKey { throw AIError.modelCatalogRequiresOAuth }
                    }
                    guard (200...299).contains(status) else { throw AIError.http(status) }
                case .data(let chunk): data.append(chunk); guard data.count <= 2 * 1024 * 1024 else { throw AIError.responseTooLarge }
                }
            }
            for item in try AIWireProtocol.modelCatalog(from: data, kind: provider.kind) {
                if provider.isGoogleCloudGemini && (!item.id.hasPrefix("gemini-") || !item.isConversation || ["-live", "-robotics"].contains(where: item.id.contains)) { continue }
                result[item.id] = item
            }
            guard result.count <= 10000 else { throw AIError.responseTooLarge }
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard provider.isGoogleCloudGemini, let next = body?["nextPageToken"] as? String, !next.isEmpty else { return result.values.sorted { $0.id < $1.id } }
            guard next.utf8.count <= 8192, seen.insert(next).inserted, let url = request.url else { throw AIError.invalidResponse }
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            var query = parts.queryItems ?? []; query.removeAll { $0.name == "pageToken" }; query.append(.init(name: "pageToken", value: next)); parts.queryItems = query
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let updated = parts.url else { throw AIError.invalidEndpoint }; request.url = updated
        }
        throw AIError.responseTooLarge
    }
}
