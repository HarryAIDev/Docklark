import AppKit
import XCTest
import SessionCore
@testable import Docklark

private final class ConnectCatalogTransport: AIHTTPTransport, @unchecked Sendable {
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.response(status: 200, contentType: "application/json"))
            let text = request.url?.path.hasSuffix("/models") == true ? #"{"data":[{"id":"gpt-6.1-terra"},{"id":"text-embedding-3-small"}]}"# : #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"OK"}]}]}"#
            continuation.yield(.data(Data(text.utf8))); continuation.finish()
        }
    }
}

@MainActor
final class AIQueryInterfaceTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-AI-query-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func wait(_ predicate: () -> Bool) async throws {
        let end = Date().addingTimeInterval(4)
        while !predicate(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate())
    }
    func testProviderKeyOnlyFlowFetchesConversationModelAndValidatesBeforeSaving() async throws {
        let store = AIStore(directory: try directory(), vault: TestAIVault())
        let settings = AISettingsController(store: store, client: AIClient(transport: ConnectCatalogTransport()))
        settings.present(); defer { settings.close() }
        settings.keyField.stringValue = "fixture-key"
        settings.modelField.stringValue = ""
        let save = try XCTUnwrap(descendants(try XCTUnwrap(settings.window?.contentView)).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.Settings.Save" })
        save.performClick(nil)
        try await wait { store.configuration.providers.count == 1 && settings.keyField.isEnabled }
        XCTAssertEqual(store.configuration.providers.first?.model, "gpt-6.1-terra")
        XCTAssertEqual(settings.modelField.stringValue, "gpt-6.1-terra")
        XCTAssertEqual(store.modelIDs(for: try XCTUnwrap(store.configuration.providers.first)), ["gpt-6.1-terra"])
        XCTAssertTrue(settings.statusLabel.stringValue.contains("已保存") || settings.statusLabel.stringValue.contains("saved"), settings.statusLabel.stringValue)
    }
    func testChatLayoutTablesAndExecutionCardsAtNarrowWidths() async throws {
        _ = NSApplication.shared
        let url = try directory()
        let workspace = SessionWindowController(store: CatalogStore(url: url.appendingPathComponent("catalog.json")), allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        let store = AIStore(directory: url.appendingPathComponent("AI"), vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let transport = ControlledAITransport()
        let assistant = AIAssistantController(workspace: workspace, store: store, client: AIClient(transport: transport))
        let window = NSWindow(contentRect: NSRect(x: 150, y: 120, width: 420, height: 760), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Docklark AI 界面验收"; window.contentViewController = assistant
        defer { assistant.stop(); window.close(); workspace.close() }
        let target = AITerminalTarget(workspaceID: workspace.workspaceID, sessionID: UUID(), generation: UUID(), endpoint: "demo@server.example:22")
        assistant.model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "测试主机", context: ""))
        var conversation = AIConversation(profileID: nil, endpoint: target.endpoint, title: "查询服务与端口")
        conversation.providerID = provider.id
        var receipt = AIMessage(role: .assistant, text: "", target: target)
        receipt.toolRecord = .init(name: "run_readonly_command", command: "ss -lntup", directory: "/srv/project", state: "完成 · exit 0", output: "tcp LISTEN 0 128 0.0.0.0:22 users:sshd")
        var answer = AIMessage(role: .assistant, text: "## 查询结果\n\n**SSH 正常运行**，结果来自实际查询。\n\n| 端口 | 服务 | 状态 |\n| --- | --- | --- |\n| TCP 22 | SSH | 正在监听 |\n| TCP 443 | HTTPS | 正在监听 |\n\n```bash\nss -lntup\n```", target: target)
        answer.providerName = "OpenAI"; answer.model = provider.model
        conversation.messages = [.init(role: .user, text: "这台机器运行了哪些服务？", target: target), receipt, answer]
        XCTAssertTrue(assistant.model.restore(conversation)); window.makeKeyAndOrderFront(nil)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: theme)
            for width in [360.0, 460.0] {
                window.setContentSize(NSSize(width: width, height: 760)); assistant.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(70))
                XCTAssertFalse(assistant.view.hasAmbiguousLayout)
                let table = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? NSTableView }.first { $0.identifier?.rawValue == "Docklark.AI.ResultTable" })
                XCTAssertEqual(table.numberOfRows, 2); XCTAssertGreaterThan(table.enclosingScrollView?.bounds.height ?? 0, 70)
                XCTAssertLessThanOrEqual(table.tableColumns.reduce(0) { $0 + $1.width }, (table.enclosingScrollView?.contentView.bounds.width ?? 0) + 1)
                let send = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.Send" })
                XCTAssertEqual(send.frame.width, 44); XCTAssertEqual(send.frame.height, 44)
                let usage = try XCTUnwrap(descendants(assistant.view).first { $0.identifier?.rawValue == "Docklark.AI.ContextUsage" })
                let usageFrame = usage.convert(usage.bounds, to: assistant.view), sendFrame = send.convert(send.bounds, to: assistant.view)
                XCTAssertEqual(usageFrame.midY, sendFrame.midY, accuracy: 1, "上下文应与模型选择和发送按钮同一行")
                XCTAssertLessThanOrEqual(usageFrame.maxX, sendFrame.minX - 2)
                XCTAssertGreaterThanOrEqual(usageFrame.width, 56)
                XCTAssertTrue(usage.toolTip?.contains("Token") == true)
                let usageLabel = try XCTUnwrap(descendants(usage).compactMap { $0 as? NSTextField }.first)
                XCTAssertTrue(usageLabel.stringValue.hasSuffix("%")); XCTAssertFalse(usageLabel.stringValue.contains("/"))
                for point in [NSPoint(x: 2, y: 2), NSPoint(x: 42, y: 42)] {
                    XCTAssertTrue(send.hitTest(send.convert(point, to: send.superview)) === send, "点击区域应覆盖完整按钮")
                }
                for control in descendants(assistant.view) where control is NSButton || control is NSTextField {
                    guard !control.isHiddenOrHasHiddenAncestor, control.enclosingScrollView == nil else { continue }
                    let frame = control.convert(control.bounds, to: assistant.view)
                    XCTAssertGreaterThanOrEqual(frame.minX, -1); XCTAssertLessThanOrEqual(frame.maxX, assistant.view.bounds.maxX + 1)
                }
                try capture(window, name: "ai-query-\(Int(width))-\(theme == .aqua ? "light" : "dark").png")
            }
        }
        let toggle = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? ActionButton }.first { $0.identifier?.rawValue == "Docklark.AI.Tool.run_readonly_command" })
        toggle.performClick(nil)
        XCTAssertTrue(descendants(assistant.view).compactMap { $0 as? NSTextView }.contains { $0.string.contains("0.0.0.0:22") && !$0.isEditable })
        assistant.model.agentMode = .suggest
        assistant.input.replaceDraft(with: "只需说明如何查看资源")
        let send = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.Send" })
        send.performClick(nil)
        try await wait { transport.count == 1 }
        assistant.view.layoutSubtreeIfNeeded()
        let stop = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.Stop" })
        XCTAssertFalse(stop.isHiddenOrHasHiddenAncestor); XCTAssertFalse(send.isHidden); XCTAssertTrue(send.isEnabled)
        XCTAssertTrue(send.accessibilityLabel() == "追加" || send.accessibilityLabel() == "Add input")
        assistant.input.replaceDraft(with: "补充：只分析磁盘")
        send.performClick(nil)
        try await wait { transport.count == 2 }
        XCTAssertEqual(assistant.input.string, "")
        XCTAssertEqual(assistant.model.active?.messages.filter { $0.role == .user }.last?.text, "补充：只分析磁盘")
        window.setContentSize(NSSize(width: 360, height: 760)); assistant.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(assistant.view.hasAmbiguousLayout)
        XCTAssertLessThanOrEqual(send.convert(send.bounds, to: assistant.view).maxX, stop.convert(stop.bounds, to: assistant.view).minX)
        XCTAssertLessThanOrEqual(stop.convert(stop.bounds, to: assistant.view).maxX, assistant.view.bounds.maxX)
        descendants(assistant.view).compactMap { $0 as? AIConversationScrollView }.first?.returnToLatest(animated: false)
        try capture(window, name: "ai-query-steering-360.png")
        XCTAssertEqual(stop.frame.width, 44); XCTAssertEqual(stop.frame.height, 44)
        let usage = try XCTUnwrap(descendants(assistant.view).first { $0.identifier?.rawValue == "Docklark.AI.ContextUsage" })
        XCTAssertEqual(usage.convert(usage.bounds, to: assistant.view).midY, stop.convert(stop.bounds, to: assistant.view).midY, accuracy: 1)
        XCTAssertTrue(stop.hitTest(stop.convert(NSPoint(x: 2, y: 2), to: stop.superview)) === stop)
        try capture(window, name: "ai-query-stop-button.png")
        stop.performClick(nil)
        XCTAssertFalse(assistant.model.isGenerating); XCTAssertFalse(send.isHidden); XCTAssertTrue(stop.isHidden)
        await assistant.model.flush()
    }
    private func capture(_ window: NSWindow, name: String) throws {
        guard let folder = UITestEvidence.directory else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), URL(fileURLWithPath: folder).appendingPathComponent(name).path]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }
}

private final class WorkbenchChainTransport: AIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        let index = lock.withLock { count += 1; return count }
        return AsyncThrowingStream { continuation in
            continuation.yield(.response(status: 200, contentType: "application/json"))
            let output: [[String: Any]] = index <= 6 ? [["type":"reasoning","encrypted_content":String(repeating:"opaque",count:9000)], ["type":"function_call","call_id":"call-\(index)","name":"get_services","arguments":"{}"]] : [["type":"message","role":"assistant","content":[["type":"output_text","text":"执行链完成"]]]]
            continuation.yield(.data(try! JSONSerialization.data(withJSONObject: ["status":"completed","output":output]))); continuation.finish()
        }
    }
}

extension AIQueryInterfaceTests {
    func testLongToolChainFitsSelectedModelInsteadOfLegacyBudget() async throws {
        let store = AIStore(directory: try directory(), vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"; provider.inputBudget = 16384
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let model = AIAssistantModel(store: store, client: AIClient(transport: WorkbenchChainTransport()))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture")
        model.follow(.init(target: target, profileID: nil, endpoint: "fixture", title: "fixture", context: "")); try model.confirmDirectory("/tmp")
        var count = 0
        model.toolExecutor = { call, _, root, _ in count += 1; return .init(name: call.name, command: "service status", directory: root, state: "完成", output: String(repeating:"真实结果 ",count:1000)) }
        XCTAssertTrue(model.send("执行多步只读查询并给我结论"))
        try await wait { !model.isGenerating }
        XCTAssertEqual(count, 6); XCTAssertEqual(model.active?.messages.last?.text, "执行链完成")
        XCTAssertFalse(model.notice.contains("预算")); await model.flush()
    }
    func testCheckedModelListPersistsAndFiltersChatChoices() async throws {
        let store = AIStore(directory: try directory(), vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"; provider.enabledModels = ["gpt-6.1-terra", "gpt-4.1-mini"]
        provider.modelContextWindows = ["gpt-4.1-mini":64000]
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        try store.cacheModels(["gpt-6.1-terra", "gpt-4.1-mini", "gpt-5-mini"], providerID: provider.id)
        XCTAssertEqual(Set(store.modelIDs(for: provider)), Set(provider.enabledModels!)); XCTAssertEqual(store.cachedModelIDs(for: provider).count, 3)
        let reopened = AIStore(directory: store.directory, vault: TestAIVault())
        let saved = try XCTUnwrap(reopened.configuration.providers.first)
        XCTAssertEqual(saved.enabledModels, provider.enabledModels); XCTAssertEqual(saved.modelContextWindows?["gpt-4.1-mini"],64000)
    }
}
