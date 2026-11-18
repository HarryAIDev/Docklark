import AppKit
import XCTest
import SessionCore
@testable import Docklark

actor TestAIVault: AISecretVault {
    var values: [String: Data] = [:]
    let key = Data(repeating: 42, count: 32)
    func read(_ account: String) -> Data? { values[account] }
    func write(_ data: Data, account: String) { values[account] = data }
    func remove(_ account: String) { values.removeValue(forKey: account) }
    func historyKey() -> Data { key }
}

private actor PausingAIHistoryVault: AISecretVault {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    func read(_ account: String) -> Data? { nil }
    func write(_ data: Data, account: String) {}
    func remove(_ account: String) {}
    func historyKey() async -> Data {
        if !released { await withCheckedContinuation { waiting.append($0) } }
        return Data(repeating: 7, count: 32)
    }
    func release() { released = true; let continuations = waiting; waiting = []; continuations.forEach { $0.resume() } }
}

final class ControlledAITransport: AIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [AsyncThrowingStream<AIHTTPEvent, Error>.Continuation] = []
    private var requests: [URLRequest] = []
    var count: Int { lock.withLock { requests.count } }
    var lastRequest: URLRequest? { lock.withLock { requests.last } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        AsyncThrowingStream { continuation in lock.withLock { requests.append(request); pending.append(continuation) } }
    }
    func complete(_ index: Int = 0, text: String = "answer", status: Int = 200) throws {
        let continuation = lock.withLock { pending[index] }
        continuation.yield(.response(status: status, contentType: "application/json"))
        let value: [String: Any] = ["choices": [["message": ["content": text], "finish_reason": "stop"]]]
        continuation.yield(.data(try JSONSerialization.data(withJSONObject: value))); continuation.finish()
    }
}

@MainActor
final class AIAssistantTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-ai-test-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func store() throws -> AIStore { AIStore(directory: try directory(), vault: TestAIVault()) }
    private func configuredStore() async throws -> AIStore {
        let store = try store(); var provider = AIProviderConfiguration(kind: .openAIChat); provider.model = "fake-model"
        try await store.save(provider, credentials: .init(apiKey: "fake-private-api-key", headers: ["X-Secret": "fake-header-secret"]), makeDefault: true)
        return store
    }
    private func environment(_ host: String, session: UUID = UUID(), generation: UUID = UUID()) -> AIEnvironmentSnapshot {
        .init(target: .init(workspaceID: UUID(), sessionID: session, generation: generation, endpoint: host), profileID: UUID(), endpoint: host, title: host, context: "Connection entry: " + host)
    }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition()); if !condition() { throw AIError.incompleteResponse }
    }
    func testProviderSecretsAreNeverInConfigAndRotationDeletesOldReference() async throws {
        let store = try await configuredStore(), old = try XCTUnwrap(store.configuration.providers.first)
        let file = store.directory.appendingPathComponent("providers.json")
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(text.contains("fake-private-api-key")); XCTAssertFalse(text.contains("fake-header-secret")); XCTAssertFalse(text.contains("X-Secret"))
        let credentials = try await store.credentials(for: old); XCTAssertEqual(credentials.apiKey, "fake-private-api-key")
        var updated = old; updated.name = "Updated"
        try await store.save(updated, credentials: .init(apiKey: "rotated"), makeDefault: true)
        let new = try XCTUnwrap(store.configuration.providers.first)
        XCTAssertNotEqual(new.secretReference, old.secretReference)
        let removed = try await store.credentials(for: old); XCTAssertTrue(removed.apiKey.isEmpty)
        try await store.remove(new.id); XCTAssertTrue(store.configuration.providers.isEmpty)
        XCTAssertNil(store.configuration.defaultProviderID)
    }
    func testUnreadableConfigIsPreservedAndCannotBeOverwritten() async throws {
        let directory = try directory(), url = directory.appendingPathComponent("providers.json"), original = Data("not-json".utf8)
        try original.write(to: url)
        let store = AIStore(directory: directory, vault: TestAIVault()); XCTAssertNotNil(store.error)
        var provider = AIProviderConfiguration(kind: .openAIChat); provider.model = "fake"
        do { try await store.save(provider, credentials: .init(apiKey: "fake"), makeDefault: true); XCTFail("Must remain read-only") } catch {}
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
    func testTerminationDrainWaitsForHistoryWritesAfterStoppingGeneration() async throws {
        let vault = PausingAIHistoryVault(), transport = ControlledAITransport()
        let store = AIStore(directory: try directory(), vault: vault)
        var provider = AIProviderConfiguration(kind: .openAIChat); provider.model = "fake"; provider.authentication = .none
        try await store.save(provider, credentials: .init(), makeDefault: true)
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport)); model.follow(environment("drain-host"))
        let id = try XCTUnwrap(model.activeID)
        XCTAssertTrue(model.send("persist before exit")); try await wait { transport.count == 1 }
        model.stopAll(); XCTAssertTrue(AIPersistenceTasks.hasPending)
        var flushed = false
        let drain = Task { await AIPersistenceTasks.flush(); flushed = true }
        try await Task.sleep(for: .milliseconds(30)); XCTAssertFalse(flushed)
        await vault.release(); await drain.value; XCTAssertTrue(flushed)
        XCTAssertFalse(AIPersistenceTasks.hasPending)
        let stored = try await store.history.load(id)
        XCTAssertEqual(stored.messages.first?.text, "persist before exit"); XCTAssertEqual(stored.messages.last?.status, .interrupted)
    }
    func testEncryptedHistoryRoundTripTamperDetectionAndDeletion() async throws {
        let store = try store()
        var conversation = AIConversation(profileID: UUID(), endpoint: "server", title: "private-title")
        conversation.messages = [.init(role: .user, text: "private-chat-content"), .init(role: .assistant, text: "partial", status: .streaming)]
        try await store.history.save(conversation)
        let file = store.directory.appendingPathComponent("History/\(conversation.id).chat")
        let sealed = try Data(contentsOf: file)
        XCTAssertNil(sealed.range(of: Data("private-chat-content".utf8))); XCTAssertNil(sealed.range(of: Data("private-title".utf8)))
        let restored = try await store.history.load(conversation.id)
        XCTAssertEqual(restored.messages.first?.text, "private-chat-content"); XCTAssertEqual(restored.messages.last?.status, .interrupted)
        var corrupted = sealed; corrupted[corrupted.startIndex] ^= 1; try corrupted.write(to: file)
        do { try await store.history.save(conversation); XCTFail("Do not overwrite a corrupt history file") } catch {}
        do { _ = try await store.history.load(conversation.id); XCTFail("Tampering must be detected") } catch {}
        XCTAssertEqual(try Data(contentsOf: file), corrupted)
        try await store.history.remove(conversation.id); XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    func testRepliesStayWithOriginalConversationAfterSwitchingTargets() async throws {
        let store = try await configuredStore(), transport = ControlledAITransport()
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let a = environment("server-A"), b = environment("server-B")
        model.follow(a); let original = try XCTUnwrap(model.activeID)
        XCTAssertTrue(model.send("diagnose", attachment: "manually-attached-log")); try await wait { transport.count == 1 }
        let payload = String(decoding: try XCTUnwrap(transport.lastRequest?.httpBody), as: UTF8.self)
        XCTAssertTrue(payload.contains("server-A")); XCTAssertTrue(payload.contains("manually-attached-log")); XCTAssertFalse(payload.contains("server-B"))
        model.follow(b); let other = try XCTUnwrap(model.activeID)
        try transport.complete(text: "```bash\necho A\n```")
        try await wait { model.conversations[original]?.messages.last?.status == .complete }
        XCTAssertEqual(model.activeID, other); XCTAssertTrue(model.active?.messages.isEmpty == true)
        XCTAssertEqual(model.conversations[original]?.messages.last?.target, a.target)
        await model.flush(); let history = try await store.history.load(original)
        XCTAssertEqual(history.endpoint, "server-A")
        XCTAssertFalse(model.restore(history))
    }
    func testStoppedLateReplyCannotOverwriteNewConversationOrExecute() async throws {
        let store = try await configuredStore(), transport = ControlledAITransport()
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport)); model.follow(environment("server"))
        let original = try XCTUnwrap(model.activeID)
        XCTAssertTrue(model.send("stop me", includeEnvironment: false)); try await wait { transport.count == 1 }
        model.stop(); model.newConversation()
        try transport.complete(text: "late output")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(model.isGenerating); XCTAssertTrue(model.active?.messages.isEmpty == true)
        XCTAssertFalse(model.conversations[original]?.messages.contains(where: { $0.text == "late output" }) == true)
        XCTAssertEqual(model.conversations[original]?.messages.last?.status, .interrupted)
        await model.flush()
    }
    func testOnlyExplicitContextIsSentAndHTTPErrorDoesNotExposeBody() async throws {
        let store = try await configuredStore(), transport = ControlledAITransport()
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport)); model.follow(environment("server"))
        XCTAssertTrue(model.send("hello fake-private-api-key", includeEnvironment: false)); try await wait { transport.count == 1 }
        let data = String(decoding: try XCTUnwrap(transport.lastRequest?.httpBody), as: UTF8.self)
        XCTAssertFalse(data.contains("fake-private-api-key")); XCTAssertFalse(data.contains("Connection entry: server"))
        try transport.complete(text: "fake-private-api-key", status: 401)
        try await wait { !model.isGenerating }
        XCTAssertTrue(model.notice.contains("401")); XCTAssertFalse(model.notice.contains("fake-private-api-key"))
        await model.flush()
    }

    private func workspace(_ fixtures: [TerminalFixture] = []) throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = try directory(), suite = "Docklark.AITest.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false,
            viewPreferences: WorkspaceViewPreferences(defaults: defaults), panelPreferences: WorkspacePanelPreferences(defaults: defaults, persists: false))
        addTeardownBlock { @MainActor in workspace.window?.close(); defaults.removePersistentDomain(forName: suite) }
        for fixture in fixtures {
            var layout = workspace.layout; layout.insert(fixture.session.id, in: layout.activePane)
            workspace.applyMovedLayout(layout, receiving: .ssh(fixture.session))
        }
        workspace.showWindow(nil); workspace.window?.setContentSize(NSSize(width: 1440, height: 900)); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        return workspace
    }
    func testStagingPinsSingleSessionAndDoesNotWriteToPTYUntilManualSend() async throws {
        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }
        let workspace = try workspace([fixture]); try await fixture.local()
        let target = try XCTUnwrap(AIEnvironmentSnapshot.capture(workspace).target)
        let controller = workspace.commandController; controller.setScope(.allWindows)
        let path = fixture.directory.appendingPathComponent("ai-command-ran")
        let command = "printf safe > " + SessionBridge.shellQuote(path.path)
        let sent = fixture.session.activity.state.lastSentAt
        XCTAssertTrue(controller.stageAICommand(command, target: target))
        XCTAssertEqual(fixture.session.activity.state.lastSentAt, sent)
        XCTAssertEqual(controller.composer.string, command)
        XCTAssertEqual(controller.currentPlan()?.recipients.map(\.sessionID), [fixture.session.id])
        XCTAssertTrue(controller.hasTemporaryScope)
        try await Task.sleep(for: .milliseconds(150)); XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        controller.sendComposer(); try await fixture.wait { FileManager.default.fileExists(atPath: path.path) }
    }
    func testAIInputCannotForwardControlCToTerminalAndIMEConfirmationDoesNotSubmit() async throws {
        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }
        let workspace = try workspace([fixture]); try await fixture.local()
        workspace.toolPanels.toggleAssistant(); let assistant = try XCTUnwrap(workspace.toolPanels.assistant)
        let window = try XCTUnwrap(workspace.window as? DocklarkWindow)
        window.makeFirstResponder(assistant.input)
        func event(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        let sent = fixture.session.activity.state.lastSentAt
        XCTAssertFalse(window.routeShortcut(try event(8, "c", .control), isKeyWindow: true))
        XCTAssertEqual(fixture.session.activity.state.lastSentAt, sent)
        var submits = 0; assistant.input.onSubmit = { submits += 1 }
        assistant.input.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        assistant.input.keyDown(with: try event(36, "\r")); XCTAssertEqual(submits, 0)
        assistant.input.unmarkText(); assistant.input.keyDown(with: try event(36, "\r")); XCTAssertEqual(submits, 1)
    }
    func testAIInputHomeAndEndMoveToCurrentLineBoundaries() throws {
        let workspace = try workspace()
        workspace.toolPanels.toggleAssistant()
        let input = try XCTUnwrap(workspace.toolPanels.assistant?.input)
        let window = try XCTUnwrap(input.window)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(input))

        let firstLine = "第一行\n"
        let middleLine = "中文🙂 mixed text"
        let draft = firstLine + middleLine + "\n最后一行"
        let lineStart = firstLine.utf16.count
        let midLine = lineStart + "中文🙂".utf16.count
        let lineEnd = lineStart + middleLine.utf16.count
        input.replaceDraft(with: draft)

        func press(_ key: NSEvent.SpecialKey, code: UInt16, flags: NSEvent.ModifierFlags) throws {
            let text = String(key.unicodeScalar)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }

        for (homeCode, endCode, flags) in [(UInt16(115), UInt16(119), NSEvent.ModifierFlags([.function, .numericPad])),
                                          (123, 124, .function)] {
            input.setSelectedRange(NSRange(location: lineEnd, length: 0))
            try press(.home, code: homeCode, flags: flags)
            XCTAssertEqual(input.selectedRange(), NSRange(location: lineStart, length: 0))

            input.setSelectedRange(NSRange(location: midLine, length: 0))
            try press(.end, code: endCode, flags: flags)
            XCTAssertEqual(input.selectedRange(), NSRange(location: lineEnd, length: 0))
        }
        XCTAssertEqual(input.string, draft)
    }
    func testPreviewMatchesRequestContextAndCodeRendererPreservesShellSyntax() async throws {
        let store = try await configuredStore(), transport = ControlledAITransport()
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport)); model.follow(environment("preview-host"))
        let preview = try await model.preview(question: "hello fake-private-api-key", attachment: "an attached log", includeEnvironment: true)
        XCTAssertTrue(preview.contains("preview-host")); XCTAssertTrue(preview.contains("an attached log")); XCTAssertFalse(preview.contains("fake-private-api-key"))
        XCTAssertEqual(transport.count, 0)
        XCTAssertTrue(model.send("hello fake-private-api-key", attachment: "an attached log")); try await wait { transport.count == 1 }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(transport.lastRequest?.httpBody)) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        for message in messages { XCTAssertTrue(preview.contains(try XCTUnwrap(message["content"] as? String))) }
        try transport.complete(); try await wait { !model.isGenerating }; await model.flush()
        let command = "printf '%s\\n' '__value__' **/*.log"
        XCTAssertEqual(AIMarkdownRenderer.render("```bash\n" + command + "\n```").string, command + "\n")
    }
    func testSettingsSupportFiveProtocolsAndRetainManualModelIDs() async throws {
        let store = try await configuredStore(), controller = AISettingsController(store: store)
        controller.present(); addTeardownBlock { @MainActor in controller.close() }
        try await wait { controller.keyField.stringValue == "fake-private-api-key" }
        XCTAssertEqual(controller.protocolPicker.numberOfItems, 5)
        XCTAssertEqual(controller.modelField.stringValue, "fake-model")
        controller.modelField.stringValue = "manually-entered-model"
        controller.window?.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .milliseconds(100))
        let root = try XCTUnwrap(controller.window?.contentView); root.layoutSubtreeIfNeeded()
        root.displayIfNeeded()
        XCTAssertFalse(root.hasAmbiguousLayout)
        if let directory = UITestEvidence.directory {
            let path = URL(fileURLWithPath: directory); try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds)); root.cacheDisplay(in: root.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: path.appendingPathComponent("ai-settings.png"))
        }
        controller.close(); XCTAssertTrue(controller.keyField.stringValue.isEmpty)
    }
    func testStagingRejectsChangedTargetAndRechecksAfterReplacementConfirmation() async throws {
        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }
        let workspace = try workspace([fixture]); try await fixture.local()
        let target = try XCTUnwrap(AIEnvironmentSnapshot.capture(workspace).target), controller = workspace.commandController
        controller.reportMessage = { _, _ in }
        XCTAssertFalse(controller.stageAICommand("echo wrong", target: .init(workspaceID: target.workspaceID, sessionID: target.sessionID, generation: UUID(), endpoint: target.endpoint)))
        controller.composer.replaceDraft(with: "existing")
        controller.approveAIReplacement = { false }
        XCTAssertFalse(controller.stageAICommand("echo replacement", target: target)); XCTAssertEqual(controller.composer.string, "existing")
        controller.approveAIReplacement = { fixture.session.close(); return true }
        XCTAssertFalse(controller.stageAICommand("echo replacement", target: target))
        XCTAssertNotEqual(controller.composer.string, "echo replacement")
    }
    func testBoundedTerminalOutputAndIndependentPanelsWithScreenshot() async throws {
        let workspace = try workspace()
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(), store: workspace.store, windows: { [weak workspace] in workspace.map { [$0] } ?? [] },
            newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        menus.installMenuRow(in: workspace)
        var provider = AIProviderConfiguration(name: "Ollama（离线截图）", kind: .ollama); provider.model = "demo-model"
        var configuration = AIConfigurationFile(); configuration.providers = [provider]; configuration.defaultProviderID = provider.id
        try AIFileIO.write(JSONEncoder().encode(configuration), to: workspace.store.file.url.deletingLastPathComponent().appendingPathComponent("AI/providers.json"))
        workspace.open(ConnectionProfile(name: "AI 测试主机", host: "server.example.invalid", username: "demo"), startImmediately: false)
        let terminal = try XCTUnwrap(workspace.selected?.terminal)
        terminal.feed(text: (1...400).map { "output-\($0) 中文\r\n" }.joined())
        try await wait { terminal.recentOutputText().contains("output-400") }
        let recent = terminal.recentOutputText(maximumLines: 10, maximumBytes: 256)
        XCTAssertTrue(recent.contains("output-400")); XCTAssertFalse(recent.contains("output-1 "))
        XCTAssertLessThanOrEqual(recent.split(separator: "\n").count, 10); XCTAssertLessThanOrEqual(recent.utf8.count, 256)
        workspace.toolPanels.toggleInspector(); workspace.toolPanels.toggleAssistant()
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(workspace.toolPanels.assistantVisible); XCTAssertTrue(workspace.toolPanels.inspectorVisible); XCTAssertTrue(workspace.toolPanels.assistantEmbedded)
        let assistant = try XCTUnwrap(workspace.toolPanels.assistant), environment = try XCTUnwrap(assistant.model.environment)
        var conversation = AIConversation(profileID: environment.profileID, endpoint: environment.endpoint, title: "排查磁盘占用")
        conversation.messages = [.init(role: .user, text: "帮我查看当前目录的磁盘占用，先解释命令。"),
                                 .init(role: .assistant, text: "可以先查看当前目录的空间占用。下面的命令仅统计，不会删除文件。\n\n```bash\ndu -sh .\n```\n\n点击填入命令框后，可检查内容再手动发送。", target: environment.target)]
        conversation.providerID = provider.id; conversation.messages[1].providerName = provider.name; conversation.messages[1].model = provider.model
        XCTAssertTrue(assistant.model.restore(conversation))
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            workspace.window?.appearance = NSAppearance(named: theme)
            let content = try XCTUnwrap(workspace.window?.contentView); content.layoutSubtreeIfNeeded()
            XCTAssertGreaterThanOrEqual(assistant.view.bounds.width, 359)
            XCTAssertFalse(assistant.view.hasAmbiguousLayout)
            if let directory = UITestEvidence.directory {
                let folder = URL(fileURLWithPath: directory); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds)); content.cacheDisplay(in: content.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("ai-panels-\(theme == .aqua ? "light" : "dark").png"))
            }
        }
        workspace.window?.setContentSize(NSSize(width: 700, height: 800)); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(workspace.toolPanels.assistantVisible); XCTAssertFalse(workspace.toolPanels.assistantEmbedded)
        let floatingSize = try XCTUnwrap(assistant.view.window).contentLayoutRect.size
        XCTAssertGreaterThanOrEqual(floatingSize.width, 459)
        XCTAssertGreaterThanOrEqual(floatingSize.height, 719)
        if let directory = UITestEvidence.directory, let content = assistant.view.window?.contentView {
            content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds)); content.cacheDisplay(in: content.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("ai-floating.png"))
        }
        XCTAssertEqual(workspace.toolPanels.assistant?.model.activeID, conversation.id)
        workspace.window?.setContentSize(NSSize(width: 1440, height: 900)); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(workspace.toolPanels.assistantEmbedded)
        workspace.toolPanels.toggleAssistant(); XCTAssertFalse(workspace.toolPanels.assistantVisible); XCTAssertTrue(workspace.toolPanels.inspectorVisible)
        var longHistory = AIConversation(profileID: environment.profileID, endpoint: environment.endpoint, title: "Long history")
        longHistory.messages = (1...60).map { .init(role: .user, text: "history-\($0)") }
        XCTAssertTrue(assistant.model.restore(longHistory))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let stack = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? ToolDocumentStack }.first)
        let earlier = try XCTUnwrap(stack.arrangedSubviews.first as? NSButton); XCTAssertFalse(earlier.isHidden); earlier.performClick(nil)
        let lines = stack.arrangedSubviews.flatMap(descendants).compactMap { $0 as? NSTextField }.map(\.stringValue).filter { $0.hasPrefix("history-") }
        XCTAssertEqual(lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }, (1...60).map { "history-\($0)" })
    }
}
