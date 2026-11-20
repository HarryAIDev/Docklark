import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SessionCore

final class AIProtocolTests: XCTestCase {
    private func provider(_ kind: AIProtocolKind) -> AIProviderConfiguration {
        var value = AIProviderConfiguration(name: kind.title, kind: kind); value.model = "test-model"; return value
    }
    private func json(_ request: URLRequest) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]) }
    func testFiveNativeRequestShapesAuthenticationAndModelListing() throws {
        for kind in AIProtocolKind.allCases {
            let configuration = provider(kind), credentials = AICredentials(apiKey: "fake-secret")
            let request = try AIWireProtocol.request(provider: configuration, credentials: credentials,
                messages: [.init(role: .user, text: "测试"), .init(role: .assistant, text: "reply")], system: "instructions")
            let body = try json(request)
            switch kind {
            case .openAIChat:
                XCTAssertEqual(request.url?.path, "/v1/chat/completions")
                XCTAssertEqual((body["messages"] as? [[String: Any]])?.count, 3)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fake-secret")
            case .openAIResponses:
                XCTAssertEqual(request.url?.path, "/v1/responses"); XCTAssertEqual(body["instructions"] as? String, "instructions")
                XCTAssertEqual(body["store"] as? Bool, false); XCTAssertNotNil(body["input"])
            case .anthropic:
                XCTAssertEqual(request.url?.path, "/v1/messages"); XCTAssertEqual(body["system"] as? String, "instructions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "fake-secret"); XCTAssertNotNil(request.value(forHTTPHeaderField: "anthropic-version"))
            case .gemini:
                XCTAssertEqual(request.url?.path, "/v1beta/models/test-model:streamGenerateContent")
                XCTAssertEqual(request.url?.query, "alt=sse"); XCTAssertNotNil(body["systemInstruction"])
                XCTAssertEqual((body["contents"] as? [[String: Any]])?.last?["role"] as? String, "model")
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "fake-secret")
            case .ollama:
                XCTAssertEqual(request.url?.path, "/api/chat"); XCTAssertNil(request.value(forHTTPHeaderField: "Authorization")); XCTAssertNotNil(body["options"])
            }
            XCTAssertNil(body["temperature"]); XCTAssertFalse(String(decoding: request.httpBody!, as: UTF8.self).contains("fake-secret"))
            let listing = try AIWireProtocol.request(provider: configuration, credentials: credentials, messages: [], system: "", models: true)
            XCTAssertEqual(listing.httpMethod, "GET"); XCTAssertNil(listing.httpBody)
            XCTAssertTrue(listing.url!.path.hasSuffix(kind == .ollama ? "/tags" : "/models"))
        }
    }
    func testCustomGatewayFullEndpointAndHeadersNeverDuplicatePaths() throws {
        var value = provider(.openAIChat); value.baseURL = "https://gateway.example/proxy/v1/chat/completions/"
        XCTAssertEqual(try AIWireProtocol.endpoint(value).path, "/proxy/v1/chat/completions")
        value.authentication = .custom; value.authenticationHeader = "X-Company-Key"
        value.endpointOverride = "https://gateway.example/custom/generate?version=2"
        let request = try AIWireProtocol.request(provider: value, credentials: .init(apiKey: "fake", headers: ["X-Tenant": "tenant"]), messages: [], system: "")
        XCTAssertEqual(request.url?.absoluteString, value.endpointOverride)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Company-Key"), "fake")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Tenant"), "tenant")
        XCTAssertEqual(try AIWireProtocol.endpoint(value, models: true).path, "/proxy/v1/models")
        value.kind = .gemini; value.baseURL = AIProtocolKind.gemini.defaultBaseURL; value.endpointOverride = ""; value.model = "models/name/with space"
        XCTAssertTrue(try AIWireProtocol.endpoint(value).absoluteString.contains("name%2Fwith%20space"))
    }
    func testCredentialURLsHeaderInjectionAndNonlocalHTTPAreRejected() throws {
        var value = provider(.openAIChat)
        for url in ["https://user:secret@example.com/v1", "https://example.com/v1?key=secret", "file:///tmp/test", "http://example.com/v1"] {
            value.baseURL = url; XCTAssertThrowsError(try value.validate())
        }
        value.baseURL = "http://127.0.0.1:1234/v1"; XCTAssertNoThrow(try value.validate())
        value.baseURL = "http://192.0.2.1/v1"; value.allowHTTP = true; XCTAssertNoThrow(try value.validate())
        XCTAssertThrowsError(try AICredentials(headers: ["X-Test": "hello\r\nAuthorization: fake"]).validate())
        XCTAssertThrowsError(try AICredentials(headers: ["Host": "elsewhere"]).validate())
        XCTAssertThrowsError(try AIWireProtocol.request(provider: provider(.anthropic), credentials: .init(), messages: [], system: ""))
        let encoded = try JSONEncoder().encode(value)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("apiKey"))
    }
    private func event(_ value: String) -> String { "data: " + value + "\r\n\r\n" }
    func testEveryProtocolStreamsSplitChineseUTF8AndUsage() throws {
        let samples: [(AIProtocolKind, String)] = [
            (.openAIChat, event(#"{"choices":[{"delta":{"content":"中文"},"finish_reason":null}]}"#) + event(#"{"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":3}}"#) + event("[DONE]")),
            (.openAIResponses, event(#"{"type":"response.output_text.delta","delta":"中文"}"#) + event(#"{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":12,"output_tokens":3}}}"#)),
            (.anthropic, event(#"{"type":"message_start","message":{"usage":{"input_tokens":12,"output_tokens":0}}}"#) + event(#"{"type":"content_block_delta","delta":{"type":"text_delta","text":"中文"}}"#) + event(#"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":3}}"#) + event(#"{"type":"message_stop"}"#)),
            (.gemini, event(#"{"candidates":[{"content":{"parts":[{"text":"中文"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":3}}"#)),
            (.ollama, #"{"message":{"content":"中文"},"done":false}"# + "\n" + #"{"message":{"content":""},"done":true,"prompt_eval_count":12,"eval_count":3}"# + "\n")
        ]
        for (kind, sample) in samples {
            var decoder = AIResponseDecoder(kind: kind, streaming: true), events: [AIStreamEvent] = []
            for byte in sample.utf8 { events += try decoder.consume(Data([byte])) }
            events += try decoder.finish()
            XCTAssertEqual(events.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(), "中文", kind.title)
            XCTAssertEqual(events.last, .finished(.stop), kind.title)
            var usage = AIUsage(); for event in events { if case .usage(let value) = event { usage.merge(value) } }
            XCTAssertEqual(usage, .init(inputTokens: 12, outputTokens: 3), kind.title)
        }
    }
    func testEveryProtocolAcceptsNonStreamingJSON() throws {
        let samples: [(AIProtocolKind, String)] = [
            (.openAIChat, #"{"choices":[{"message":{"content":"OK"},"finish_reason":"stop"}]}"#),
            (.openAIResponses, #"{"status":"completed","error":null,"incomplete_details":null,"output":[{"type":"message","content":[{"type":"output_text","text":"OK"}]}]}"#),
            (.anthropic, #"{"content":[{"type":"text","text":"OK"}],"stop_reason":"end_turn"}"#),
            (.gemini, #"{"candidates":[{"content":{"parts":[{"text":"OK"}]},"finishReason":"STOP"}]}"#),
            (.ollama, #"{"message":{"content":"OK"},"done":true}"#)
        ]
        for (kind, sample) in samples {
            var decoder = AIResponseDecoder(kind: kind, streaming: false)
            XCTAssertTrue(try decoder.consume(Data(sample.utf8)).isEmpty)
            XCTAssertEqual(try decoder.finish(), [.text("OK"), .finished(.stop)])
        }
    }
    func testResponsesErrorsKeepOnlyKnownCodesAcrossJSONAndSSE() throws {
        let samples: [(String, Bool, AIError)] = [
            (#"{"status":"failed","error":{"code":"server_error","message":"private-detail"}}"#, false, .service(nil, "server_error")),
            (#"{"type":"response.failed","response":{"error":{"code":"insufficient_quota"}}}"#, true, .service(nil, "insufficient_quota")),
            (#"{"type":"error","code":"rate_limit_exceeded","message":"private-detail"}"#, true, .service(nil, "rate_limit_exceeded")),
            (#"{"type":"error","error":{"code":"private-detail","message":"private-detail"}}"#, true, .service(nil, "provider_error"))
        ]
        for (payload, streaming, expected) in samples {
            var decoder = AIResponseDecoder(kind: .openAIResponses, streaming: streaming)
            XCTAssertThrowsError(try {
                _ = try decoder.consume(Data((streaming ? event(payload) : payload).utf8))
                _ = try decoder.finish()
            }()) { error in
                XCTAssertEqual(error as? AIError, expected)
                XCTAssertFalse(error.localizedDescription.contains("private-detail"))
                XCTAssertFalse((error as? AIError)?.responseDiagnosticFields.values.contains("private-detail") == true)
            }
        }
    }
    func testSSECommentsMultilineFramesAndIncompleteAnswers() throws {
        var decoder = AIResponseDecoder(kind: .openAIChat, streaming: true)
        let data = ": heartbeat\n\nevent: chunk\ndata: {\ndata: \"choices\": [{\"delta\":{\"content\":\"partial\"}}]}\n\n"
        XCTAssertEqual(try decoder.consume(Data(data.utf8)), [.text("partial")])
        XCTAssertThrowsError(try decoder.finish()) { XCTAssertEqual($0 as? AIError, .incompleteResponse) }
        decoder = AIResponseDecoder(kind: .openAIChat, streaming: true)
        _ = try decoder.consume(Data((event(#"{"choices":[{"delta":{"content":"partial"},"finish_reason":"length"}]}"#) + event("[DONE]")).utf8))
        XCTAssertEqual(try decoder.finish().last, .finished(.length))
        decoder = AIResponseDecoder(kind: .anthropic, streaming: true)
        XCTAssertThrowsError(try decoder.consume(Data(event(#"{"type":"error","error":{"message":"must not expose secrets"}}"#).utf8)))
    }
    func testModelsDecoderAndContextBudgetKeepCompleteTurns() throws {
        XCTAssertEqual(try AIWireProtocol.models(from: Data(#"{"models":[{"name":"models/a"},{"name":"models/b"}]}"#.utf8), kind: .gemini), ["a", "b"])
        XCTAssertEqual(try AIWireProtocol.models(from: Data(#"{"data":[{"id":"x"},{"id":"x"}]}"#.utf8), kind: .openAIChat), ["x"])
        let messages: [AIMessage] = [.init(role: .user, text: String(repeating: "old", count: 200)), .init(role: .assistant, text: "answer"), .init(role: .user, text: "new")]
        let request = try AIContextPolicy.requestMessages(messages, system: "system", budget: 500)
        XCTAssertEqual(request.omitted, 2); XCTAssertEqual(request.messages.map(\.text), ["new"])
        XCTAssertThrowsError(try AIContextPolicy.requestMessages([.init(role: .user, text: String(repeating: "x", count: 500))], system: "", budget: 300))
    }
    func testCommandCardsNeverExposeIncompleteOrNonShellExecution() throws {
        var message = AIMessage(role: .assistant, text: "Run:\n```bash\nprintf '%s' '{{literal}}'\n```\n```python\nprint(1)\n```\n```sh\nunfinished")
        let blocks = AICommandPolicy.blocks(in: message)
        XCTAssertEqual(blocks.count, 2); XCTAssertTrue(blocks[0].isShell); XCTAssertFalse(blocks[1].isShell)
        XCTAssertEqual(blocks[0].text, "printf '%s' '{{literal}}'")
        for status in [AIMessageStatus.streaming, .truncated, .interrupted, .failed] {
            message.status = status; XCTAssertTrue(AICommandPolicy.blocks(in: message).isEmpty)
        }
        for command in ["\u{1b}[200~rm", "echo x\r", "echo\u{0}", ""] { XCTAssertThrowsError(try AICommandPolicy.validate(command)) }
        XCTAssertNoThrow(try AICommandPolicy.validate("printf '%s\\n' test\necho done"))
    }
    func testRedactionRemovesKnownSecretsPrivateKeysAndCommonCredentialPatterns() {
        let input = "Authorization: Bearer credential\napi_key=abc123\npassword: \"p a s s\"\n-----BEGIN OPENSSH PRIVATE KEY-----\nprivate\n-----END OPENSSH PRIVATE KEY-----\nmy-own-key\nnormal log line"
        let text = AIContextPolicy.redact(input, secrets: ["my-own-key"])
        for secret in ["credential", "abc123", "p a s s", "private", "my-own-key"] { XCTAssertFalse(text.contains(secret), secret) }
        XCTAssertTrue(text.contains("normal log line"))
    }
    func testBoundsRespectUTF8AndChatGatewayTokenFieldIsConfigurable() throws {
        for tail in [false, true] {
            let text = AIContextPolicy.bounded(String(repeating: "中文", count: 100), maximumBytes: 100, tail: tail)
            XCTAssertLessThanOrEqual(text.utf8.count, 100); XCTAssertFalse(text.contains("\u{fffd}"))
        }
        var configuration = provider(.openAIChat)
        configuration.baseURL = "https://gateway.example/v1"
        for field in AIChatTokenField.allCases {
            configuration.chatTokenField = field
            let request = try AIWireProtocol.request(provider: configuration, credentials: .init(apiKey: "test"), messages: [], system: "")
            XCTAssertEqual(try json(request)[field.rawValue] as? Int, configuration.maxOutputTokens)
        }
    }
    func testOfficialOpenAIUpgradesLegacyTokenFieldButGatewaysKeepTheirSelection() throws {
        var configuration = provider(.openAIChat)
        configuration.model = "gpt-5-mini"; configuration.chatTokenField = .maxTokens
        var request = try AIWireProtocol.request(provider: configuration, credentials: .init(apiKey: "test"), messages: [], system: "")
        XCTAssertNil(try json(request)["max_tokens"])
        XCTAssertEqual(try json(request)["max_completion_tokens"] as? Int, configuration.maxOutputTokens)
        configuration.endpointOverride = "https://gateway.example/custom/chat"
        request = try AIWireProtocol.request(provider: configuration, credentials: .init(apiKey: "test"), messages: [], system: "")
        XCTAssertEqual(try json(request)["max_tokens"] as? Int, configuration.maxOutputTokens)
        XCTAssertNil(try json(request)["max_completion_tokens"])
    }
}
