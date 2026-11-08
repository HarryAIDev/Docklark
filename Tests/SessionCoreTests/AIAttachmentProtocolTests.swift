import XCTest
import Foundation
@testable import SessionCore

final class AIAttachmentProtocolTests: XCTestCase {
    private func image() -> AIAttachment { .init(name: "fixture.png", data: Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/lp0AAAAASUVORK5CYII=")!, mimeType: "image/png", width: 1, height: 1) }
    func testFiveProtocolsEncodeImageBytesAndTextFilesWithoutDroppingContent() throws {
        for kind in AIProtocolKind.allCases {
            var provider = AIProviderConfiguration(kind: kind); provider.model = "vision-fixture"; provider.streaming = false
            var message = AIMessage(role: .user, text: "Read these attachments")
            message.attachments = [.init(name: "config.txt", text: "port=7429"), image()]
            let request = try AIWireProtocol.request(provider: provider, credentials: .init(apiKey: "fixture"), messages: [message], system: "Test")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let serialized = String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes]), as: UTF8.self)
            XCTAssertTrue(serialized.contains("7429"), kind.rawValue)
            XCTAssertTrue(serialized.contains(image().data!.base64EncodedString()), kind.rawValue)
            switch kind {
            case .openAIResponses: XCTAssertTrue(serialized.contains("input_image")); XCTAssertNotNil(body["input"])
            case .openAIChat: XCTAssertTrue(serialized.contains("image_url"))
            case .anthropic: XCTAssertTrue(serialized.contains("media_type")); XCTAssertTrue(serialized.contains("base64"))
            case .gemini: XCTAssertTrue(serialized.contains("inlineData")); XCTAssertNotNil(body["contents"])
            case .ollama: XCTAssertTrue(serialized.contains("images"))
            }
        }
    }
    func testUnsupportedModelAndMalformedAttachmentAreRejectedBeforeRequest() throws {
        var provider = AIProviderConfiguration(kind: .openAIChat); provider.model = "deepseek-v4-pro"
        var message = AIMessage(role: .user, text: "Read image"); message.attachments = [image()]
        XCTAssertThrowsError(try AIWireProtocol.request(provider: provider, credentials: .init(apiKey: "fixture"), messages: [message], system: "")) { XCTAssertEqual($0 as? AIError, .imageNotSupported) }
        var bad = image(); bad.mimeType = "application/x-secret"
        XCTAssertThrowsError(try bad.validate())
        bad = image(); bad.pixelWidth = -1; XCTAssertThrowsError(try bad.validate())
        XCTAssertThrowsError(try AIAttachment.validate(Array(repeating: image(), count: 9)))
    }
    func testImageCostParticipatesInContextFitAndAttachmentHistoryMigrates() throws {
        var message = AIMessage(role: .user, text: "short"); message.attachments = [image()]
        XCTAssertGreaterThan(image().estimatedImageTokens, 0)
        XCTAssertThrowsError(try AIContextPolicy.requestMessages([message], system: "", budget: 300))
        let data = try JSONEncoder().encode(message); XCTAssertEqual(try JSONDecoder().decode(AIMessage.self, from: data), message)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]); legacy["attachments"] = nil
        XCTAssertNil(try JSONDecoder().decode(AIMessage.self, from: JSONSerialization.data(withJSONObject: legacy)).attachments)
    }
    func testCatalogOAuthNeverChangesChatAuthenticationOrLeaksToOtherHosts() throws {
        var provider = AIProviderConfiguration(kind: .gemini); provider.model = "gemini-4-argon"
        provider.baseURL = "https://aiplatform.googleapis.com/v1beta1/projects/test/locations/global/publishers/google"
        var credentials = AICredentials(apiKey: "fixture-key", headers: ["Authorization": "must-not-override-oauth"]); credentials.catalogAccessToken = "fixture-oauth"
        let catalog = try AIWireProtocol.request(provider: provider, credentials: credentials, messages: [], system: "", models: true)
        XCTAssertEqual(catalog.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-oauth"); XCTAssertNil(catalog.value(forHTTPHeaderField: "x-goog-api-key"))
        credentials.headers = [:]
        let chat = try AIWireProtocol.request(provider: provider, credentials: credentials, messages: [], system: "")
        XCTAssertEqual(chat.value(forHTTPHeaderField: "x-goog-api-key"), "fixture-key"); XCTAssertNil(chat.value(forHTTPHeaderField: "Authorization"))
        provider.baseURL = "https://gateway.example/v1beta"
        let custom = try AIWireProtocol.request(provider: provider, credentials: credentials, messages: [], system: "", models: true)
        XCTAssertNil(custom.value(forHTTPHeaderField: "Authorization"))
    }
    func testPKCERequestUsesLoopbackAndPreservesFormEscapes() throws {
        let client = GoogleOAuthClient(clientID: "123-fixture.apps.googleusercontent.com", clientSecret: "fixture+secret")
        let nonce = String(repeating: "a", count: 43), redirect = "http://127.0.0.1:58123/oauth/callback/test"
        let url = try GoogleOAuthRequests.authorizationURL(client: client, redirectURI: redirect, state: nonce, challenge: nonce)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "code_challenge_method" }?.value, "S256")
        XCTAssertEqual(query.first { $0.name == "access_type" }?.value, "offline")
        XCTAssertThrowsError(try GoogleOAuthRequests.authorizationURL(client: client, redirectURI: "http://0.0.0.0:81/oauth/callback/test", state: nonce, challenge: nonce))
        let request = try GoogleOAuthRequests.tokenRequest(client: client, code: "a+b=c", verifier: nonce, redirectURI: redirect)
        let body = String(decoding: request.httpBody!, as: UTF8.self); XCTAssertTrue(body.contains("a%2Bb%3Dc")); XCTAssertTrue(body.contains("fixture%2Bsecret"))
        XCTAssertEqual(request.url?.host, "oauth2.googleapis.com"); XCTAssertNil(request.url?.query)
    }
    func testUsageTotalAndCachedInputAreNotLost() throws {
        var gemini = AIResponseDecoder(kind: .gemini, streaming: false)
        let events = try gemini.consume(Data(#"{"candidates":[{"content":{"parts":[{"text":"ok"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":100,"candidatesTokenCount":20,"thoughtsTokenCount":30,"totalTokenCount":150}}"#.utf8)) + gemini.finish()
        XCTAssertTrue(events.contains(.usage(.init(inputTokens: 100, outputTokens: 20, totalTokens: 150))))
        XCTAssertEqual(AIContextUsageSnapshot.countLabel(251), "251")
        XCTAssertEqual(AIContextUsageSnapshot.countLabel(21500), "21.5K")
    }
}
