import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SessionCore

private struct GoogleCatalogTransport: AIHTTPTransport {
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        AsyncThrowingStream { c in c.yield(.response(status: 401, contentType: "application/json")); c.finish() }
    }
}
final class AIProviderCompatibilityTests: XCTestCase {
    func testKimiK3UsesCompletionTokenFieldOnlyOnOfficialEndpoints() throws {
        var p = AIProviderConfiguration(name: "Kimi", kind: .openAIChat)
        p.baseURL = "https://api.moonshot.cn/v1"; p.model = "kimi-k3.1-pro"
        func body() throws -> [String: Any] {
            let request = try AIWireProtocol.request(provider: p, credentials: .init(apiKey: "fixture"), messages: [.init(role: .user, text: "hi")], system: "test")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        }
        var value = try body(); XCTAssertNotNil(value["max_completion_tokens"]); XCTAssertNil(value["max_tokens"])
        XCTAssertNil(value["temperature"]); XCTAssertNil(value["reasoning_effort"])
        p.baseURL = "https://custom.example/v1"; value = try body(); XCTAssertNotNil(value["max_tokens"])
    }
    func testGoogleCloudCatalogUsesPublisherResourceWithoutChangingGeneration() throws {
        var p = AIProviderConfiguration(kind: .gemini); p.model = "gemini-4-argon"
        p.baseURL = "https://aiplatform.googleapis.com/v1beta1/projects/project-a/locations/global/publishers/google"
        XCTAssertEqual(try AIWireProtocol.endpoint(p, models: true).path, "/v1beta1/publishers/google/models")
        XCTAssertEqual(try AIWireProtocol.endpoint(p).path, "/v1beta1/projects/project-a/locations/global/publishers/google/models/gemini-4-argon:streamGenerateContent")
        let data = Data(#"{"publisherModels":[{"name":"publishers/google/models/gemini-4-argon"},{"name":"publishers/google/models/gemini-3.8-flash"}]}"#.utf8)
        XCTAssertEqual(try AIWireProtocol.models(from: data, kind: .gemini), ["gemini-3.8-flash", "gemini-4-argon"])
        p.baseURL = "https://custom.example/v1/projects/a/locations/global/publishers/google"
        XCTAssertFalse(p.isGoogleCloudGemini)
        XCTAssertEqual(try AIWireProtocol.endpoint(p, models: true).path, "/v1/projects/a/locations/global/publishers/google/models")
    }
    func testCloudAPIKeyCatalogErrorExplainsManualModelsWhileBearerKeepsAuthenticationError() async throws {
        var p = AIProviderConfiguration(kind: .gemini); p.model = "gemini-3.8-flash"
        p.baseURL = "https://aiplatform.googleapis.com/v1beta1/publishers/google"
        for auth in [AIAuthentication.googleKey, .bearer] {
            p.authentication = auth
            do { _ = try await AIClient(transport: GoogleCatalogTransport()).models(provider: p, credentials: .init(apiKey: "fixture")); XCTFail("Expected catalog failure") }
            catch { XCTAssertEqual(error as? AIError, auth == .googleKey ? .modelCatalogRequiresOAuth : .http(401)) }
        }
    }
    func testRequestedModelsHaveKnownCapacityAndToolSupportAndGoogleKeysAreRedacted() {
        for model in ["kimi-k3", "kimi-k3.1-pro", "deepseek-flash", "deepseek-v4-pro", "gemini-3.8-flash", "gemini-4-argon"] {
            XCTAssertEqual(AIModelDescriptor(id: model).toolSupport, true)
            XCTAssertEqual(AIContextCapacity.knownWindow(model), 1_048_576)
        }
        let key = "AIza" + String(repeating: "x", count: 35)
        XCTAssertEqual(AIContextPolicy.redact("example " + key), "example [REDACTED]")
    }
}
