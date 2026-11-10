import AppKit
import XCTest
import SessionCore
@testable import Docklark

/// Explicit opt-in only. Uses a caller-provided key over stdin; never prints or copies a key.
@MainActor
final class AIInstalledAcceptanceTests: XCTestCase {
    func testInstalledOpenAIModelsAndNativeToolRoundtrip() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_INSTALLED_AI_LIVE"] == "1", "Opt-in real API request using an in-memory credential")
        let directory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Docklark/AI")
        let store = AIStore(directory: directory, writable: { false })
        var provider = try XCTUnwrap(store.configuration.providers.first(where: { $0.baseURL.contains("api.openai.com") }))
        guard ProcessInfo.processInfo.environment["DOCKLARK_LIVE_AI_STDIN"] == "1" else {
            throw XCTSkip("Run scripts/test-ai-live.sh to provide the key through a protected stdin pipe.")
        }
        let bytes = FileHandle.standardInput.readDataToEndOfFile()
        guard bytes.count <= 16384, let key = String(data: bytes, encoding: .utf8), !key.isEmpty else { throw AIError.missingKey }
        let credentials = AICredentials(apiKey: key)
        try credentials.validate()
        let client = AIClient()
        let models = try await client.models(provider: provider, credentials: credentials)
        XCTAssertTrue(models.contains(provider.model))
        print("INSTALLED_AI_MODELS_OK count=\(models.count)")
        let choices = [provider.model, "gpt-4.1-mini"].filter { models.contains($0) }
        for name in choices {
            provider.model = name
            for kind in (name.hasPrefix("gpt-6") ? [AIProtocolKind.openAIResponses] : [.openAIResponses, .openAIChat]) {
                provider.kind = kind; provider.timeout = 60; provider.maxOutputTokens = 2048; provider.temperature = nil
                let prompt: [AIMessage] = [.init(role: .user, text: "Call get_environment exactly once. Then state the returned operating system. Do not guess.")]
                let definitions = [AIToolPolicy.definitions[0]]
                var turn: AIToolTurn?
                for try await event in client.stream(provider: provider, credentials: credentials, messages: prompt, system: "Use the provided tool to answer.", tools: definitions) {
                    if case .toolTurn(let value) = event { turn = value }
                }
                let actual = try XCTUnwrap(turn); XCTAssertEqual(actual.calls.count, 1); XCTAssertEqual(actual.calls[0].name, "get_environment")
                let exchange = AIToolExchange(turn: actual, results: [.init(call: actual.calls[0], output: "OS=TEST_LINUX_24.04; read-only protocol test, no remote execution")])
                var text = "", completed = false
                for try await event in client.stream(provider: provider, credentials: credentials, messages: prompt, system: "Use the provided tool to answer.", tools: definitions, exchanges: [exchange]) {
                    if case .text(let value) = event { text += value }; if case .finished(.stop) = event { completed = true }
                }
                XCTAssertTrue(completed); XCTAssertTrue(text.contains("24.04"))
                print("INSTALLED_AI_TOOL_ROUNDTRIP_OK protocol=\(kind.rawValue) model=\(name)")
            }
        }
    }
}
