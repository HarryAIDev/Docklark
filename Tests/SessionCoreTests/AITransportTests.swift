import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SessionCore

private final class AIHTTPFixtureProtocol: URLProtocol, @unchecked Sendable {
    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var starts = 0
        private var stops = 0
        var started: Int { lock.withLock { starts } }
        var stopped: Int { lock.withLock { stops } }
        func start() { lock.withLock { starts += 1 } }
        func stop() { lock.withLock { stops += 1 } }
    }
    static let state = State()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "ai-tests.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.state.start()
        let path = request.url!.path
        if path == "/timeout" { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return }
        let status = path == "/unauthorized" ? 401 : 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let data = Data("data: {\"choices\":[{\"delta\":{\"content\":\"中文\"}}]}\n\n".utf8)
        let split = data.firstIndex(of: 0xe4)! + 1
        client?.urlProtocol(self, didLoad: data.prefix(split)); client?.urlProtocol(self, didLoad: data.suffix(from: split))
        if path == "/slow" { return }
        client?.urlProtocol(self, didLoad: Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { Self.state.stop() }
}

@MainActor
final class AITransportTests: XCTestCase {
    private func client() -> AIClient {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [AIHTTPFixtureProtocol.self]
        return AIClient(transport: URLSessionAITransport(configuration: configuration))
    }
    private func provider(_ path: String) -> AIProviderConfiguration {
        var provider = AIProviderConfiguration(kind: .openAIChat); provider.model = "fake"; provider.endpointOverride = "https://ai-tests.invalid" + path
        provider.authentication = .none; return provider
    }
    func testURLSessionDelegateDeliversSplitUTF8SSEAndCompletes() async throws {
        var events: [AIStreamEvent] = []
        for try await event in client().stream(provider: provider("/stream"), credentials: .init(), messages: [.init(role: .user, text: "test")], system: "test") { events.append(event) }
        XCTAssertEqual(events, [.accepted, .text("中文"), .finished(.stop)])
    }
    func testHTTPAndNetworkErrorsRemainStructured() async throws {
        for (path, expected) in [("/unauthorized", AIError.http(401)), ("/timeout", AIError.network(URLError.timedOut.rawValue))] {
            do {
                for try await _ in client().stream(provider: provider(path), credentials: .init(), messages: [.init(role: .user, text: "test")], system: "test") {}
                XCTFail("Expected a failure")
            } catch { XCTAssertEqual(error as? AIError, expected) }
        }
    }
    func testCancellationStopsTheUnderlyingURLSessionTask() async throws {
        let started = AIHTTPFixtureProtocol.state.started, stopped = AIHTTPFixtureProtocol.state.stopped
        let client = client(), provider = provider("/slow")
        let task = Task {
            for try await _ in client.stream(provider: provider, credentials: .init(), messages: [.init(role: .user, text: "test")], system: "test") {}
        }
        let deadline = Date().addingTimeInterval(3)
        while AIHTTPFixtureProtocol.state.started == started && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel(); _ = await task.result
        while AIHTTPFixtureProtocol.state.stopped == stopped && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(AIHTTPFixtureProtocol.state.stopped, stopped)
    }
}
