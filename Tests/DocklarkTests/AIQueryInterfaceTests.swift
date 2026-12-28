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
    func testPermissionPickerExplainsTheThreeModesAndScopesTrustToTheCurrentTarget() async throws {
        _ = NSApplication.shared
        let folder = try directory()
        let workspace = SessionWindowController(store: CatalogStore(url: folder.appendingPathComponent("catalog.json")),
                                                allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        let store = AIStore(directory: folder.appendingPathComponent("AI"), vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.3-astra"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let assistant = AIAssistantController(workspace: workspace, store: store, client: AIClient(transport: ControlledAITransport()))
        let window = NSWindow(contentRect: NSRect(x: 150, y: 160, width: 420, height: 560), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Docklark · 终端 AI"; window.contentViewController = assistant
        defer { assistant.stop(); window.close(); workspace.close() }
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 460, height: 560))
        window.makeKeyAndOrderFront(nil)
        let picker = try XCTUnwrap(descendants(assistant.view).first { $0.identifier?.rawValue == "Docklark.AI.Mode" } as? NSPopUpButton)
        let target = AITerminalTarget(workspaceID: workspace.workspaceID, sessionID: UUID(), generation: UUID(), endpoint: "demo@server.example", routeGeneration: UUID())
        func follow(_ target: AITerminalTarget) {
            assistant.model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "测试主机", context: ""))
        }
        follow(target)
        XCTAssertEqual(picker.itemArray.prefix(3).map(\.title), ["逐条批准", "替我判断", "完全信任"])
        XCTAssertTrue(picker.itemArray[3].isSeparatorItem)
        XCTAssertEqual(picker.selectedItem?.title, "替我判断")
        XCTAssertTrue(picker.itemArray[2].subtitle?.contains("删除") == true)
        for mode in [AIAgentMode.confirm, .suggest, .readOnly, .trusted] {
            let option = try XCTUnwrap(picker.itemArray.first { $0.representedObject as? String == mode.rawValue })
            picker.select(option); XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            XCTAssertEqual(assistant.model.agentMode, mode)
            XCTAssertEqual(picker.toolTip, option.subtitle)
        }
        assistant.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertLessThan(picker.frame.width, 105)
        XCTAssertGreaterThan(picker.frame.width, 40)
        try capture(window, name: "ai-permission-trusted.png")
        if UITestEvidence.directory != nil, let menu = picker.menu {
            let screenshot: @MainActor () -> Void = {
                defer { menu.cancelTrackingWithoutAnimation() }
                if let popup = NSApp.windows.first(where: { $0.isVisible && $0.level == .popUpMenu }) {
                    do { try self.capture(popup, name: "ai-permission-menu.png") }
                    catch { XCTFail(error.localizedDescription) }
                }
            }
            let timer = Timer(timeInterval: 0.45, repeats: false) { _ in
                MainActor.assumeIsolated { screenshot() }
            }
            RunLoop.main.add(timer, forMode: .eventTracking)
            menu.popUp(positioning: picker.selectedItem, at: NSPoint(x: 0, y: picker.bounds.minY), in: picker)
            timer.invalidate()
        }
        for other in [
            AITerminalTarget(workspaceID: target.workspaceID, sessionID: UUID(), generation: UUID(), endpoint: target.endpoint),
            AITerminalTarget(workspaceID: target.workspaceID, sessionID: target.sessionID, generation: UUID(), endpoint: target.endpoint),
            AITerminalTarget(workspaceID: target.workspaceID, sessionID: target.sessionID, generation: target.generation, endpoint: target.endpoint, routeGeneration: UUID())
        ] {
            follow(other)
            XCTAssertEqual(assistant.model.agentMode, .readOnly); XCTAssertEqual(picker.selectedItem?.title, "替我判断")
        }
        follow(target)
        XCTAssertEqual(picker.selectedItem?.title, "完全信任")
        follow(.init(workspaceID: target.workspaceID, sessionID: UUID(), generation: UUID(), endpoint: "local:macOS"))
        XCTAssertEqual(picker.selectedItem?.title, "仅建议"); XCTAssertFalse(picker.isEnabled)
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
    func testComposerReclaimsEmptyStatusSpaceAndRestoresNoticeAfterHistory() async throws {
        _ = NSApplication.shared
        let url = try directory()
        let workspace = SessionWindowController(store: CatalogStore(url: url.appendingPathComponent("catalog.json")), allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        let store = AIStore(directory: url.appendingPathComponent("AI"), vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let transport = ControlledAITransport()
        let assistant = AIAssistantController(workspace: workspace, store: store, client: AIClient(transport: transport))
        let window = NSWindow(contentRect: NSRect(x: 150, y: 120, width: 460, height: 760), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Docklark AI 输入区布局验收"; window.contentViewController = assistant
        defer { assistant.stop(); window.close(); workspace.close() }
        assistant.model.follow(.init(target: nil, profileID: nil, endpoint: "demo@server.example:22", title: "测试主机", context: ""))
        var conversation = AIConversation(profileID: nil, endpoint: "demo@server.example:22", title: "检查磁盘空间")
        conversation.providerID = provider.id
        conversation.messages = [.init(role: .user, text: "检查这台机器的磁盘空间，指出需要关注的挂载点。"), .init(role: .assistant, text: "## 磁盘检查结果\n\n根分区使用率为 **93%**，剩余约 **62 GiB**，建议关注日志与编译缓存的增长。\n\nInode 使用率正常，可继续检查大目录。")]
        XCTAssertTrue(assistant.model.restore(conversation)); window.makeKeyAndOrderFront(nil)
        assistant.input.replaceDraft(with: "继续查看根分区中占用最大的目录")
        let status = try XCTUnwrap(assistant.statusLabel.superview as? NSStackView)
        let retry = try XCTUnwrap(status.arrangedSubviews.compactMap { $0 as? NSButton }.first)
        let composer = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? NSBox }.first { descendants($0).contains(assistant.input) })
        let scroll = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? AIConversationScrollView }.first)
        let history = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.History" })
        let browser = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? AIHistoryBrowserView }.first)
        let close = try XCTUnwrap(descendants(browser).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.History.Close" })
        func frame(_ child: NSView) -> NSRect { child.convert(child.bounds, to: assistant.view) }
        func settleLayout() async throws {
            assistant.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(70))
            assistant.view.layoutSubtreeIfNeeded()
        }
        let notices = ["查询暂时失败，请稍后重试。", "查询暂时失败，请检查网络连接后重试。\n已有结果和当前草稿均已保留。"]
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: theme)
            for width in [360.0, 460.0] {
                window.setContentSize(NSSize(width: width, height: 760)); assistant.model.setNotice("")
                try await settleLayout()
                let name = "ai-composer-\(Int(width))-\(theme == .aqua ? "light" : "dark")"
                XCTAssertTrue(status.isHidden, "无提示时应收起整条状态栏")
                XCTAssertEqual(frame(composer).minY, 12, accuracy: 1, "输入框底部只保留面板边距")
                let composerHeight = composer.bounds.height, conversationHeight = scroll.bounds.height
                XCTAssertEqual(assistant.input.enclosingScrollView?.bounds.height ?? 0, 76, accuracy: 1)
                try capture(window, name: name + "-empty.png")
                for (index, notice) in notices.enumerated() {
                    assistant.model.setNotice(notice); try await settleLayout()
                    XCTAssertFalse(status.isHiddenOrHasHiddenAncestor); XCTAssertFalse(retry.isHiddenOrHasHiddenAncestor); XCTAssertTrue(retry.isEnabled)
                    XCTAssertEqual(assistant.statusLabel.stringValue, notice)
                    XCTAssertEqual(frame(status).minY, 12, accuracy: 1)
                    XCTAssertEqual(frame(composer).minY, frame(status).maxY + 9, accuracy: 1)
                    XCTAssertEqual(composer.bounds.height, composerHeight, accuracy: 1)
                    XCTAssertLessThan(scroll.bounds.height, conversationHeight)
                    XCTAssertFalse(assistant.view.hasAmbiguousLayout)
                    for control in [assistant.statusLabel, retry] {
                        let rect = frame(control)
                        XCTAssertGreaterThanOrEqual(rect.minX, -1); XCTAssertLessThanOrEqual(rect.maxX, assistant.view.bounds.maxX + 1)
                        XCTAssertGreaterThanOrEqual(rect.minY, 0); XCTAssertLessThanOrEqual(rect.maxY, frame(composer).minY)
                    }
                    try capture(window, name: name + "-notice-\(index + 1).png")
                }
                for notice in ["", notices[1]] {
                    assistant.model.setNotice(notice); history.performClick(nil); try await settleLayout()
                    XCTAssertFalse(browser.isHiddenOrHasHiddenAncestor); XCTAssertTrue(composer.isHiddenOrHasHiddenAncestor); XCTAssertTrue(status.isHidden)
                    assistant.model.setNotice(notice)
                    XCTAssertTrue(status.isHidden, "历史页刷新不能重新显示对话状态栏")
                    close.performClick(nil); try await settleLayout()
                    XCTAssertTrue(browser.isHidden); XCTAssertFalse(composer.isHiddenOrHasHiddenAncestor)
                    XCTAssertEqual(status.isHidden, notice.isEmpty)
                    XCTAssertEqual(assistant.statusLabel.stringValue, notice)
                    XCTAssertFalse(assistant.view.hasAmbiguousLayout)
                    if notice.isEmpty { XCTAssertEqual(frame(composer).minY, 12, accuracy: 1) }
                }
                assistant.model.setNotice(""); try await settleLayout()
                XCTAssertTrue(status.isHidden); XCTAssertEqual(frame(composer).minY, 12, accuracy: 1)
                XCTAssertEqual(scroll.bounds.height, conversationHeight, accuracy: 1)
                XCTAssertEqual(assistant.input.string, "继续查看根分区中占用最大的目录")
            }
        }
        XCTAssertEqual(transport.count, 0)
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
        model.toolExecutor = { execution, _ in count += 1; return .init(name: execution.call.name, command: "service status", directory: execution.directory, state: "完成", output: String(repeating:"真实结果 ",count:1000)) }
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
