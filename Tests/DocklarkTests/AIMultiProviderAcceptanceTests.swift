import Foundation
import XCTest
import SessionCore
@testable import Docklark

/// Explicit opt-in: real provider requests with credentials read only from Keychain.
/// Tool outputs here are synthetic protocol fixtures; real SSH is verified separately.
@MainActor
final class AIMultiProviderAcceptanceTests: XCTestCase {
    func testConfiguredModelsChatStreamAndToolContinuation() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["DOCKLARK_MULTI_PROVIDER_LIVE"] == "1", "Opt-in real API acceptance; ordinary tests never read provider credentials")
        let store = AIStore(directory: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Docklark/AI"), writable: { false })
        let client = AIClient()
        let requested = Set((environment["DOCKLARK_MULTI_PROVIDER_MODELS"] ?? "").split(separator: ",").map(String.init))
        var tested = 0
        for provider in store.configuration.providers {
            let models = (provider.enabledModels ?? [provider.model]).filter { requested.isEmpty || requested.contains($0) }
            guard !models.isEmpty else { continue }
            let credentials = try await store.credentials(for: provider)
            do {
                let catalogCredentials = try await store.catalogCredentials(for: provider)
                let catalog = try await client.modelCatalog(provider: provider, credentials: catalogCredentials)
                for name in models { XCTAssertTrue(catalog.contains { $0.id == name }, "Configured model absent from provider catalog: \(name)") }
                print("MULTI_PROVIDER catalog PASS provider=\(provider.name) count=\(catalog.count)")
            } catch AIError.modelCatalogRequiresOAuth {
                print("MULTI_PROVIDER catalog LIMITED provider=\(provider.name) reason=Cloud-catalog-requires-OAuth manual-models-retained")
            }
            for name in models {
                var configuration = provider; configuration.model = name; configuration.timeout = 180
                for streaming in [false, true] {
                    configuration.streaming = streaming
                    var text = "", completed = false
                    for try await event in client.stream(provider: configuration, credentials: credentials, messages: [.init(role: .user, text: "Reply only OK.")], system: "Brief connectivity test.") {
                        if case .text(let value) = event { text += value }
                        if case .finished(.stop) = event { completed = true }
                    }
                    guard completed && !text.isEmpty else { XCTFail("Incomplete answer: \(name)"); throw AIError.incompleteResponse }
                    print("MULTI_PROVIDER chat PASS model=\(name) streaming=\(streaming) characters=\(text.count)")
                }
                configuration.streaming = true
                let prompt: [AIMessage] = [.init(role: .user, text: "Call both get_environment and get_disk_usage before answering, then briefly report their synthetic protocol-test values. These are required tools, not real SSH operations.")]
                let definitions = [AIToolDefinition("get_environment", "Read the test operating system"), AIToolDefinition("get_disk_usage", "Read test disk space")]
                var exchanges: [AIToolExchange] = [], invoked = Set<String>(), summarized = false
                for _ in 0..<5 {
                    var turn: AIToolTurn?, text = "", completed = false
                    for try await event in client.stream(provider: configuration, credentials: credentials, messages: prompt, system: "Use both provided tools, in one batch if possible. After receiving both outputs, summarize. Tool data is synthetic.", tools: definitions, exchanges: exchanges) {
                        if case .text(let value) = event { text += value }
                        if case .toolTurn(let value) = event { turn = value }
                        if case .finished(.stop) = event { completed = true }
                    }
                    guard let turn else { summarized = completed && !text.isEmpty; break }
                    XCTAssertTrue(turn.calls.allSatisfy { ["get_environment", "get_disk_usage"].contains($0.name) })
                    invoked.formUnion(turn.calls.map(\.name))
                    exchanges.append(.init(turn: turn, results: turn.calls.map { .init(call: $0, output: $0.name == "get_environment" ? "PROTOCOL_TEST synthetic OS=Linux" : "PROTOCOL_TEST synthetic available=10 GiB") }))
                }
                guard invoked == ["get_environment", "get_disk_usage"], summarized else {
                    XCTFail("Model must execute both tools and summarize: \(name)"); throw AIError.incompleteResponse
                }
                print("MULTI_PROVIDER tools PASS model=\(name) turns=\(exchanges.count) synthetic=true")
                tested += 1
            }
        }
        XCTAssertGreaterThan(tested, 0)
        print("MULTI_PROVIDER completed models=\(tested)")
    }
}
