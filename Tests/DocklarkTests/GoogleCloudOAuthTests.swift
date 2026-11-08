import Foundation
import XCTest
import SessionCore
@testable import Docklark

private final class OAuthFixtureTransport: AIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock(); private var calls = 0
    var count: Int { lock.withLock { calls } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        lock.withLock { calls += 1 }
        return AsyncThrowingStream { c in
            let task = Task {
                do {
                    try await Task.sleep(for: .milliseconds(40))
                    c.yield(.response(status: 200, contentType: "application/json"))
                    let body: [String: Any] = ["access_token": "fixture-access", "refresh_token": "fixture-refresh", "expires_in": 3600, "scope": GoogleOAuthRequests.scope]
                    c.yield(.data(try JSONSerialization.data(withJSONObject: body))); c.finish()
                } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor
final class GoogleCloudOAuthTests: XCTestCase {
    private let client = GoogleOAuthClient(clientID: "123-fixture.apps.googleusercontent.com", clientSecret: "fixture-client-secret")
    private func fixture() async throws -> (AIStore, AIProviderConfiguration) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkOAuthCheck-" + UUID().uuidString)
        let store = AIStore(directory: folder, vault: TestAIVault())
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        var provider = AIProviderConfiguration(name: "Google Cloud", kind: .gemini); provider.model = "gemini-4-argon"
        provider.baseURL = "https://aiplatform.googleapis.com/v1beta1/projects/test/locations/global/publishers/google"
        try await store.save(provider, credentials: .init(apiKey: "fixture-chat-key"), makeDefault: true)
        try await store.saveGoogleClient(client, providerID: provider.id)
        try await store.saveGoogleToken(.init(clientID: client.clientID, accessToken: "expired", refreshToken: "fixture-refresh", expiresAt: .distantPast, scope: GoogleOAuthRequests.scope), providerID: provider.id)
        return (store, store.configuration.providers[0])
    }
    func testRefreshIsSingleFlightPreservesChatKeyAndNeverWritesTokensToJSON() async throws {
        let (store, provider) = try await fixture(), transport = OAuthFixtureTransport(), tokenClient = GoogleOAuthTokenClient(transport: transport)
        async let first = store.catalogCredentials(for: provider, tokenClient: tokenClient)
        async let second = store.catalogCredentials(for: provider, tokenClient: tokenClient)
        let results = try await [first, second]
        XCTAssertEqual(transport.count, 1); XCTAssertTrue(results.allSatisfy { $0.catalogAccessToken == "fixture-access" && $0.apiKey == "fixture-chat-key" })
        let json = try String(contentsOf: store.directory.appendingPathComponent("providers.json"), encoding: .utf8)
        for value in ["fixture-refresh", "fixture-access", "fixture-client-secret", "fixture-chat-key"] { XCTAssertFalse(json.contains(value)) }
        let token = try await store.googleToken(for: provider.id); XCTAssertTrue(token?.isValid() == true)
        try await store.disconnectGoogle(provider.id)
        let next = try await store.catalogCredentials(for: provider); XCTAssertNil(next.catalogAccessToken); XCTAssertEqual(next.apiKey, "fixture-chat-key")
    }
    func testLogoutDuringRefreshCannotRestoreTokens() async throws {
        let (store, provider) = try await fixture(), transport = OAuthFixtureTransport()
        let task = Task { try await store.catalogCredentials(for: provider, tokenClient: .init(transport: transport)) }
        let end = Date().addingTimeInterval(3)
        while transport.count == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try await store.disconnectGoogle(provider.id)
        _ = await task.result
        let token = try await store.googleToken(for: provider.id); XCTAssertNil(token)
    }
    func testLoopbackRejectsWrongStateAndStripsCodeOnCompletion() async throws {
        let transport = OAuthFixtureTransport(), flow = GoogleCloudLogin(tokenClient: .init(transport: transport))
        var authorization: URL?
        let task = Task { try await flow.authorize(client: client) { authorization = $0 } }
        defer { flow.cancel(); task.cancel() }
        let end = Date().addingTimeInterval(4)
        while authorization == nil, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        let query = try XCTUnwrap(URLComponents(url: XCTUnwrap(authorization), resolvingAgainstBaseURL: false)?.queryItems)
        var callback = try XCTUnwrap(URLComponents(string: XCTUnwrap(query.first { $0.name == "redirect_uri" }?.value)))
        let state = try XCTUnwrap(query.first { $0.name == "state" }?.value)
        XCTAssertEqual(callback.host, "127.0.0.1")
        callback.queryItems = [.init(name: "state", value: "wrong"), .init(name: "code", value: "fixture-code")]
        let (_, bad) = try await URLSession.shared.data(from: XCTUnwrap(callback.url)); XCTAssertEqual((bad as? HTTPURLResponse)?.statusCode, 400)
        XCTAssertEqual(transport.count, 0)
        callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "fixture-code")]
        let (_, completed) = try await URLSession.shared.data(from: XCTUnwrap(callback.url))
        XCTAssertEqual(completed.url?.path, "/complete"); XCTAssertNil(completed.url?.query)
        let token = try await task.value; XCTAssertEqual(token.accessToken, "fixture-access"); XCTAssertEqual(transport.count, 1)
    }
}
