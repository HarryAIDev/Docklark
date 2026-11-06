import AppKit
import CryptoKit
import Darwin
import XCTest
import SessionCore
@testable import Docklark

/// Explicitly opt-in. Credentials arrive through a no-echo terminal or a temporary Keychain reference.
/// Environment variables contain only opt-in flags, a model ID, a report directory and an account ID.
private actor AILiveVault: AISecretVault {
    private let backend = AIKeychainVault.shared
    private var accounts = Set<String>()
    private let historyAccount = "live-history-" + UUID().uuidString
    private let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    func read(_ account: String) async throws -> Data? { try await backend.read(account) }
    func write(_ data: Data, account: String) async throws { accounts.insert(account); try await backend.write(data, account: account) }
    func remove(_ account: String) async throws { try await backend.remove(account); accounts.remove(account) }
    func historyKey() async throws -> Data { try await write(key, account: historyAccount); return key }
    func cleanup() async { for account in accounts { try? await backend.remove(account) }; accounts = [] }
}

private final class AILiveTransport: AIHTTPTransport, @unchecked Sendable {
    private let base = URLSessionAITransport()
    private let lock = NSLock()
    private var records: [[String: String]] = []
    var diagnostics: [[String: String]] { lock.withLock { records } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var status = 0, errorData = Data()
                do {
                    for try await event in base.events(for: request) {
                        switch event {
                        case .response(let code, _): status = code
                        case .data(let bytes): if status >= 400 && errorData.count < 8192 { errorData.append(bytes.prefix(8192 - errorData.count)) }
                        }
                        if status < 400 { continuation.yield(event) }
                    }
                    var record = ["path": request.url?.path ?? "", "http": String(status)]
                    if let body = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any], let error = body["error"] as? [String: Any] {
                        for field in ["type", "code", "param"] {
                            if let value = error[field] as? String, value.count <= 100,
                               value.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }) { record[field] = value }
                        }
                    }
                    lock.withLock { records.append(record) }
                    if status >= 400 { continuation.finish(throwing: AIError.http(status)) } else { continuation.finish() }
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor
final class AILiveAcceptanceTests: XCTestCase {
    private var results: [[String: String]] = []
    private func enabled() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_LIVE_AI"] == "1", "Opt-in real OpenAI acceptance; no credentials are read by ordinary tests.")
    }
    private func seedAccount() throws -> String {
        let name = ProcessInfo.processInfo.environment["DOCKLARK_LIVE_AI_ACCOUNT"] ?? ""
        guard name.hasPrefix("live-openai-"), UUID(uuidString: String(name.dropFirst(12))) != nil else { throw AIError.invalidConfiguration }
        return name
    }
    private func readKeyWithoutEcho() throws -> String {
        guard isatty(STDIN_FILENO) == 1 else { throw AIError.missingKey }
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { throw AIError.missingKey }
        var quiet = original; quiet.c_lflag &= ~tcflag_t(ECHO | ECHONL)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &quiet) == 0 else { throw AIError.missingKey }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }
        FileHandle.standardOutput.write(Data("LIVE_AI_READY_FOR_SECRET_INPUT\n".utf8))
        var bytes = Data()
        while bytes.count < 16384 {
            var byte: UInt8 = 0
            guard Darwin.read(STDIN_FILENO, &byte, 1) == 1 else { throw AIError.missingKey }
            if byte == 10 || byte == 13 { break }; bytes.append(byte)
        }
        guard let key = String(data: bytes, encoding: .utf8), key.hasPrefix("sk-"), key.count > 30 else { throw AIError.missingKey }
        return key
    }
    private func credentials() async throws -> AICredentials {
        let account = try seedAccount()
        if let data = try await AIKeychainVault.shared.read(account) { return try JSONDecoder().decode(AICredentials.self, from: data) }
        let credentials = AICredentials(apiKey: try readKeyWithoutEcho())
        try await AIKeychainVault.shared.write(JSONEncoder().encode(credentials), account: account)
        FileHandle.standardOutput.write(Data("LIVE_AI_SECRET_STORED_IN_TEMPORARY_KEYCHAIN\n".utf8))
        return credentials
    }
    private func record(_ name: String, _ status: String, _ detail: String = "") {
        results.append(["case": name, "status": status, "detail": detail])
        print("LIVE_AI \(name): \(status) \(detail)")
    }
    private func report(_ transport: AILiveTransport) throws {
        let directory = ProcessInfo.processInfo.environment["DOCKLARK_LIVE_AI_REPORT"] ?? ""
        guard !directory.isEmpty else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["results": results, "http": transport.diagnostics], options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url.appendingPathComponent("live-results.json"), options: .atomic)
    }
    private func exchange(_ client: AIClient, provider: AIProviderConfiguration, credentials: AICredentials,
                          messages: [AIMessage], system: String = "Respond briefly. This is a connectivity test.") async throws -> String {
        var text = "", finished = false
        for try await event in client.stream(provider: provider, credentials: credentials, messages: messages, system: system) {
            if case .text(let delta) = event { text += delta }
            if case .finished(.stop) = event { finished = true }
        }
        guard finished, !text.isEmpty else { throw AIError.incompleteResponse }; return text
    }
    func testRealOpenAIAvailabilityAndAssistantWorkflow() async throws {
        try enabled()
        let credentials = try await credentials(), transport = AILiveTransport(), client = AIClient(transport: transport)
        defer { try? report(transport) }
        var provider = AIProviderConfiguration(name: "OpenAI live acceptance")
        provider.timeout = 60; provider.maxOutputTokens = 2048
        let models: [String]
        do { models = try await client.models(provider: provider, credentials: credentials); record("model-list", "PASS", "count=\(models.count)") }
        catch { record("model-list", "FAIL", (error as? AIError)?.localizedDescription ?? "request failed"); throw error }
        let requested = ProcessInfo.processInfo.environment["DOCKLARK_LIVE_AI_MODEL"]
        guard let selected = requested ?? ["gpt-5-mini", "gpt-5.4-mini", "gpt-4.1-mini", "gpt-4o-mini"].first(where: { models.contains($0) }) else { throw AIError.invalidConfiguration }
        provider.model = selected; record("selected-model", "INFO", selected)
        let prompt = AIMessage(role: .user, text: "Reply only with OK.")
        for (name, kind, streaming) in [("chat-stream-default", AIProtocolKind.openAIChat, true), ("responses-stream", .openAIResponses, true), ("responses-json", .openAIResponses, false)] {
            var configuration = provider; configuration.kind = kind; configuration.streaming = streaming
            do {
                let text = try await exchange(client, provider: configuration, credentials: credentials, messages: [prompt])
                record(name, "PASS", "characters=\(text.count)")
            } catch { record(name, "FAIL", (error as? AIError)?.localizedDescription ?? "request failed") }
        }
        // Explicit advanced setting is also checked; it does not silently hide a broken default.
        provider.kind = .openAIChat; provider.chatTokenField = .maxCompletionTokens
        do {
            let first = try await exchange(client, provider: provider, credentials: credentials, messages: [.init(role: .user, text: "请只回复：连接正常")])
            let second = try await exchange(client, provider: provider, credentials: credentials, messages: [.init(role: .user, text: "请只回复：连接正常"), .init(role: .assistant, text: first), .init(role: .user, text: "请再只回复：多轮正常")])
            record("chat-stream-multiturn", "PASS", "characters=\(first.count + second.count)")
        } catch { record("chat-stream-multiturn", "FAIL", (error as? AIError)?.localizedDescription ?? "request failed") }
        if results.contains(where: { $0["status"] == "FAIL" }) { XCTFail("Live API cases failed; see the sanitized live-results.json report."); return }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-AI-Live-\(UUID())"), vault = AILiveVault()
        let store = AIStore(directory: directory, vault: vault)
        addTeardownBlock { await vault.cleanup(); try? FileManager.default.removeItem(at: directory) }
        try await store.save(provider, credentials: credentials, makeDefault: true)
        let loaded = try await store.credentials(for: XCTUnwrap(store.configuration.providers.first))
        XCTAssertTrue(loaded.apiKey == credentials.apiKey, "Keychain roundtrip must preserve the supplied credential.")
        record("keychain-provider-save", "PASS")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let settings = AISettingsController(store: store, client: client)
        settings.present(); addTeardownBlock { @MainActor in settings.close() }
        let loadingDeadline = Date().addingTimeInterval(10)
        while settings.keyField.stringValue.isEmpty && Date() < loadingDeadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(settings.keyField.stringValue == credentials.apiKey, "Settings must load credentials through Keychain.")
        let testConnection = try XCTUnwrap(descendants(XCTUnwrap(settings.window?.contentView)).compactMap { $0 as? NSButton }.first { $0.title == toolText("测试连接", "Test connection") })
        XCTAssertTrue(testConnection.isEnabled); testConnection.performClick(nil)
        let testingDeadline = Date().addingTimeInterval(90)
        while !testConnection.isEnabled && Date() < testingDeadline { try await Task.sleep(for: .milliseconds(50)) }
        let connected = settings.statusLabel.stringValue.contains(toolText("连接正常", "connection succeeded"))
        record("settings-test-connection-button", connected ? "PASS" : "FAIL", connected ? "" : settings.statusLabel.stringValue)
        guard connected else { XCTFail("Native Test connection failed."); return }
        settings.close()

        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }; try await fixture.local()
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")), allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        var layout = workspace.layout; layout.insert(fixture.session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(fixture.session))
        let controller = AIAssistantController(workspace: workspace, store: store, client: client)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 800), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller; window.title = "Docklark AI live acceptance"
        window.setContentSize(NSSize(width: 480, height: 800))
        addTeardownBlock { @MainActor in controller.stop(); window.close(); workspace.window?.close(); await AIPersistenceTasks.flush() }
        workspace.showWindow(nil); window.makeKeyAndOrderFront(nil)
        let before = fixture.session.activity.state.lastSentAt
        controller.input.replaceDraft(with: "请给出只读命令 uname -s，用 bash 代码块展示，再用一句中文解释。不要运行命令。")
        controller.input.onSubmit?()
        XCTAssertTrue(controller.input.string.isEmpty); XCTAssertTrue(controller.model.isGenerating)
        let deadline = Date().addingTimeInterval(90)
        while controller.model.isGenerating && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let answer = try XCTUnwrap(controller.model.active?.messages.last)
        XCTAssertEqual(answer.status, .complete, controller.model.notice)
        let block = try XCTUnwrap(AICommandPolicy.blocks(in: answer).first(where: { $0.isShell && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == "uname -s" }))
        let target = try XCTUnwrap(AIEnvironmentSnapshot.capture(workspace).target)
        XCTAssertTrue(workspace.commandController.stageAICommand(block.text, target: target))
        XCTAssertEqual(fixture.session.activity.state.lastSentAt, before)
        record("live-command-generation-and-stage", "PASS", "whitelisted read-only command; staging wrote no terminal bytes")
        workspace.commandController.sendComposer(); try await fixture.wait { fixture.output.contains("Darwin") }
        record("explicit-local-command-send", "PASS", "uname -s returned Darwin")
        await controller.model.flush()
        let conversation = try XCTUnwrap(controller.model.active)
        let history = try await store.history.load(conversation.id)
        XCTAssertEqual(history.messages.last?.text, answer.text)
        record("encrypted-history-roundtrip", "PASS")
        let reportDirectory = ProcessInfo.processInfo.environment["DOCKLARK_LIVE_AI_REPORT"] ?? ""
        if !reportDirectory.isEmpty, let content = window.contentView {
            content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds)); content.cacheDisplay(in: content.bounds, to: bitmap)
            try FileManager.default.createDirectory(atPath: reportDirectory, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: reportDirectory).appendingPathComponent("live-assistant.png"))
        }
        controller.model.newConversation()
        controller.input.replaceDraft(with: "请生成200行测试数据，格式固定为 0001:streaming-test，每行序号递增。不要前言和解释。")
        controller.input.onSubmit?()
        let streamingDeadline = Date().addingTimeInterval(90)
        while controller.model.isGenerating && (controller.model.active?.messages.last?.role != .assistant || (controller.model.active?.messages.last?.text.isEmpty ?? true)) && Date() < streamingDeadline { try await Task.sleep(for: .milliseconds(20)) }
        let stopButton = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.Stop" })
        let stopDetail = "running=\(controller.model.isGenerating), state=\(controller.model.active?.messages.last?.status.rawValue ?? "missing"), characters=\(controller.model.active?.messages.last?.text.count ?? 0), enabled=\(stopButton.isEnabled)"
        let wasGenerating = stopButton.isEnabled; stopButton.performClick(nil)
        let stopped = wasGenerating && !controller.model.isGenerating && controller.model.active?.messages.last?.status == .interrupted
        XCTAssertTrue(stopped, "The Stop button must interrupt an actual streamed assistant reply.")
        record("native-stop-generation-button", stopped ? "PASS" : "FAIL", stopDetail)
        controller.stop(); await AIPersistenceTasks.flush()
    }
    func testRemoveTemporaryLiveKeychainSeed() async throws {
        try enabled()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_LIVE_AI_CLEANUP"] == "1", "Cleanup runs explicitly after real API validation.")
        let account = try seedAccount(); try await AIKeychainVault.shared.remove(account)
        let remaining = try await AIKeychainVault.shared.read(account)
        XCTAssertTrue(remaining == nil); print("LIVE_AI_TEMPORARY_KEYCHAIN_SEED_REMOVED")
    }
}
