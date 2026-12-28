import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AIStreamingExperienceTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func testIncrementalMarkdownMatchesWholeRenderingAndReusesCompletedLines() {
        let renderer = AIStreamingMarkdownRenderer()
        let source = "# 标题\n**粗体** 和 `代码`，中文 👩🏽‍💻\n\n```sh\nprintf '中文\\n'\n```\n最后一行"
        var prefix = ""
        for character in source {
            prefix.append(character)
            XCTAssertTrue(renderer.render(prefix).isEqual(to: AIMarkdownRenderer.render(prefix)), "增量与完整 Markdown 结果必须一致")
        }
        for replacement in ["改写前文\n普通文本", "", "~~~\ncode\n~~~\n后文"] {
            XCTAssertTrue(renderer.render(replacement).isEqual(to: AIMarkdownRenderer.render(replacement)))
        }
        let complete = String(repeating: "已经完成的 **段落**。\n", count: 100)
        _ = renderer.render(complete)
        let before = renderer.renderedLineCount
        for count in 1...120 { _ = renderer.render(complete + String(repeating: "增", count: count)) }
        XCTAssertEqual(renderer.renderedLineCount - before, 120, "已完成的 100 行不应随每个新字重复解析")
    }
    func testStreamingReusesTextCodeAndTableUntilCompletion() throws {
        _ = NSApplication.shared
        let prefix = "开场说明\n\n| 服务 | 状态 |\n| --- | --- |\n| SSH | 正常 |\n\n```sh\necho ok\n```\n\n"
        var message = AIMessage(role: .assistant, text: prefix + "继续说明", status: .streaming)
        let row = AIMessageRow(message: message, stage: { _, _ in }, save: { _ in }, execute: { _, _ in })
        func table() throws -> NSTableView { try XCTUnwrap(descendants(row).compactMap { $0 as? NSTableView }.first) }
        func intro() throws -> NSTextField { try XCTUnwrap(descendants(row).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "Docklark.AI.ResponseText" && $0.stringValue.hasPrefix("开场说明") }) }
        func code() throws -> NSTextField { try XCTUnwrap(descendants(row).compactMap { $0 as? NSTextField }.first { $0.stringValue == "echo ok" }) }
        let originalTable = try table(), originalText = try intro(), originalCode = try code()
        for count in 1...150 {
            message.text = prefix + "继续说明" + String(repeating: "新内容", count: count)
            row.update(message)
            XCTAssertTrue(try table() === originalTable); XCTAssertTrue(try intro() === originalText); XCTAssertTrue(try code() === originalCode)
        }
        message.status = .complete; row.update(message)
        XCTAssertTrue(try table() === originalTable); XCTAssertTrue(try code() === originalCode)
        XCTAssertTrue(descendants(row).contains { $0.identifier?.rawValue == "Docklark.AI.StageCommand" && !$0.isHiddenOrHasHiddenAncestor })
    }
    func testLiveTableAddsRowsWithoutReplacingItsTableOrColumns() async throws {
        _ = NSApplication.shared
        let result = AIMarkdownTable(headers: ["项目", "结果"], rows: [["目录", "/root"]])
        let view = AIResultTableView(result, allowsExport: false)
        let root = NSStackView(views: [view, NSView()]); root.orientation = .vertical; root.alignment = .leading
        view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 461, height: 620), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; pin(root, to: window.contentView!); window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let table = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTableView }.first), columns = table.tableColumns
        let next = AIMarkdownTable(headers: result.headers, rows: result.rows + [["主机", "omc"], ["磁盘", String(repeating: "这是完整结果，不应截断。", count: 5)]])
        view.update(next, allowsExport: true)
        for _ in 0..<4 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(descendants(view).contains { $0 === table }); XCTAssertEqual(table.numberOfRows, 3)
        XCTAssertTrue(zip(columns, table.tableColumns).allSatisfy { $0 === $1 })
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        XCTAssertLessThanOrEqual(table.rect(ofRow: 2).maxY, scroll.documentVisibleRect.maxY + 0.5)
        XCTAssertFalse(scroll.hasHorizontalScroller)
    }
    func testEmptyAssistantRowOnlyShowsThinkingWhileStreaming() {
        _ = NSApplication.shared
        var message = AIMessage(role: .assistant, text: "", status: .streaming)
        let row = AIMessageRow(message: message, stage: { _, _ in }, save: { _ in }, execute: { _, _ in })
        func showsThinking() -> Bool {
            descendants(row).compactMap { $0 as? NSTextField }.contains {
                $0.stringValue.contains(toolText("正在思考…", "Thinking…")) && !$0.isHiddenOrHasHiddenAncestor
            }
        }
        XCTAssertTrue(showsThinking())
        for status in [AIMessageStatus.failed, .interrupted, .truncated, .complete] {
            message.status = status
            row.update(message)
            XCTAssertFalse(showsThinking())
            XCTAssertFalse(descendants(row).compactMap { $0 as? NSButton }.contains { !$0.isHiddenOrHasHiddenAncestor })
        }
    }
    func testDisplayUpdatesCoalesceAndCompletionFlushesWithoutDelayedReplay() async throws {
        var calls = 0
        let display = AIFrameCoalescer { calls += 1 }
        for _ in 0..<1000 { display.request() }
        XCTAssertEqual(calls, 0)
        try await Task.sleep(for: .milliseconds(60)); XCTAssertEqual(calls, 1)
        display.request(); display.request(immediate: true); XCTAssertEqual(calls, 2)
        try await Task.sleep(for: .milliseconds(40)); XCTAssertEqual(calls, 2)
        display.request(); display.cancel()
        try await Task.sleep(for: .milliseconds(40)); XCTAssertEqual(calls, 2)
    }
    func testFollowingMovesGraduallyAndManualReadingStaysInPlace() async throws {
        _ = NSApplication.shared
        let scroll = AIConversationScrollView(); scroll.hasVerticalScroller = true; scroll.reducesMotion = { false }
        let document = StreamingDocument(frame: NSRect(x: 0, y: 0, width: 380, height: 1200)); scroll.documentView = document
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 380, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll; window.makeKeyAndOrderFront(nil)
        defer { scroll.stopAnimation(); window.close() }
        scroll.layoutSubtreeIfNeeded(); scroll.returnToLatest(animated: false)
        let start = scroll.contentView.bounds.minY
        document.setFrameSize(NSSize(width: 380, height: 1440)); scroll.contentDidChange()
        try await Task.sleep(for: .milliseconds(65))
        let intermediate = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(intermediate, start); XCTAssertGreaterThan(scroll.distanceFromLatest, 1, "输出应连续移动，不能一帧直接跳到终点")
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 100, wheel2: 0, wheel3: 0))
        scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertFalse(scroll.followsLatest)
        let reading = scroll.contentView.bounds.minY
        document.setFrameSize(NSSize(width: 380, height: 1700)); scroll.contentDidChange()
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(scroll.contentView.bounds.minY, reading, accuracy: 0.5, "查看旧消息时不能被新输出拉回底部")
        scroll.returnToLatest(animated: false); XCTAssertTrue(scroll.followsLatest); XCTAssertLessThan(scroll.distanceFromLatest, 0.5)
        scroll.reducesMotion = { true }
        document.setFrameSize(NSSize(width: 380, height: 1900)); scroll.contentDidChange()
        XCTAssertLessThan(scroll.distanceFromLatest, 0.5, "遵守系统减少动态效果设置")
    }
    func testProgrammaticLayoutCorrectionDoesNotPretendTheUserScrolledUp() {
        _ = NSApplication.shared
        let scroll = AIConversationScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let document = StreamingDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1200)); scroll.documentView = document
        scroll.returnToLatest(animated: false); scroll.prepareContentUpdate(streaming: true)
        let end = scroll.contentView.bounds.minY
        scroll.contentView.scroll(to: NSPoint(x: 0, y: end - 32)); scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertTrue(scroll.followsLatest, "布局校正不能被当作用户上翻，否则后续输出会停止跟随")
        scroll.contentDidChange(immediate: true)
        XCTAssertLessThan(scroll.distanceFromLatest, 0.5)
    }
    func testOverlayKeepsContentWidthAndDrawsOnlyThreePointThumb() {
        _ = NSApplication.shared
        let scroll = AIConversationScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scroll.hasVerticalScroller = true
        let document = StreamingDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 200)); scroll.documentView = document
        scroll.layoutSubtreeIfNeeded(); let width = scroll.contentView.bounds.width
        scroll.scrollerStyle = .legacy
        XCTAssertEqual(scroll.scrollerStyle, .overlay, "系统偏好变化不能插入旧式滚动条槽导致文字反复换行")
        document.setFrameSize(NSSize(width: 400, height: 1200)); scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.width, width, accuracy: 0.5)
        let vertical = AIThinScroller(frame: NSRect(x: 0, y: 0, width: 16, height: 200))
        let horizontal = AIThinScroller(frame: NSRect(x: 0, y: 0, width: 200, height: 16))
        XCTAssertEqual(vertical.visibleKnobRect.width, 3); XCTAssertEqual(horizontal.visibleKnobRect.height, 3)
        XCTAssertTrue(AIThinScroller.isCompatibleWithOverlayScrollers)
        XCTAssertTrue(scroll.verticalScroller is AIThinScroller)
        if let bar = scroll.verticalScroller as? AIThinScroller {
            bar.doubleValue = 0.5; bar.knobProportion = 0.3
            let native = bar.rect(for: .knob)
            XCTAssertFalse(native.isEmpty)
            XCTAssertTrue(native.contains(bar.visibleKnobRect), "细条必须位于系统滑块的绘制裁剪区内，不能被裁掉")
            XCTAssertEqual(bar.visibleKnobRect.intersection(native).width, 3)
        }
    }
    func testTemporaryMarkdownHeightCorrectionDoesNotBounceFollowPositionBackwards() async throws {
        _ = NSApplication.shared
        let scroll = AIConversationScrollView(); scroll.hasVerticalScroller = true; scroll.reducesMotion = { false }
        let document = StreamingDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1200)); scroll.documentView = document
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 400, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll; window.makeKeyAndOrderFront(nil)
        defer { scroll.stopAnimation(); window.close() }
        scroll.layoutSubtreeIfNeeded(); scroll.returnToLatest(animated: false); scroll.prepareContentUpdate(streaming: true)
        let before = scroll.contentView.bounds.minY
        document.setFrameSize(NSSize(width: 400, height: 1152)); scroll.contentDidChange()
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.minY, before - 0.5)
        document.setFrameSize(NSSize(width: 400, height: 1240)); scroll.contentDidChange()
        var previous = before
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(16))
            let current = scroll.contentView.bounds.minY
            XCTAssertGreaterThanOrEqual(current, previous - 0.5, "Markdown 重排后自动跟随不能先回弹再追赶")
            previous = current
        }
        XCTAssertTrue(scroll.followsLatest); XCTAssertLessThan(scroll.contentView.contentInsets.bottom, 0.5)
    }
    func testOneToolBatchIsVisibleThenExecutesSeriallyBeforeSingleSummaryRequest() async throws {
        let (model, transport) = try await fixture()
        var executed: [String] = [], running = 0, peak = 0
        model.toolExecutor = { execution, _ in
            let call = execution.call, root = execution.directory
            running += 1; peak = max(peak, running)
            let command = try call.parameters()["command"] ?? ""; executed.append(command)
            try await Task.sleep(for: .milliseconds(100)); running -= 1
            return .init(name: call.name, command: command, directory: root, state: "完成 · exit 0 · 当前终端", output: "ACTUAL_" + command)
        }
        XCTAssertTrue(model.send("依次查询目录、系统和磁盘"))
        try await wait { model.active?.messages.filter { $0.toolRecord != nil }.count == 3 }
        let queued = model.active!.messages.compactMap(\.toolRecord)
        XCTAssertEqual(queued.map(\.command), BatchStreamTransport.commands)
        XCTAssertEqual(queued.map(\.state), ["执行中", "等待执行", "等待执行"])
        XCTAssertEqual(queued.map(\.callID), ["batch-0", "batch-1", "batch-2"])
        for (index, receipt) in queued.enumerated() {
            let parameters = try JSONSerialization.jsonObject(with: Data(receipt.arguments!.utf8)) as? [String: String]
            XCTAssertEqual(parameters?["command"], BatchStreamTransport.commands[index])
            XCTAssertNil(receipt.exitCode); XCTAssertNil(receipt.executedCommand)
        }
        try await wait { !model.isGenerating }
        XCTAssertEqual(executed, BatchStreamTransport.commands); XCTAssertEqual(peak, 1)
        XCTAssertEqual(transport.requests.count, 2, "一次接收完整批次，全部执行后才向模型发送汇总请求")
        XCTAssertEqual(model.active?.messages.last?.text, "全部查询完成")
        let response = String(decoding: transport.requests[1], as: UTF8.self)
        for command in BatchStreamTransport.commands { XCTAssertTrue(response.contains("ACTUAL_" + command)) }
    }
    func testStoppingBatchCancelsEveryQueuedCommandWithoutExecutingIt() async throws {
        let (model, transport) = try await fixture(); var executed: [String] = []
        model.toolExecutor = { execution, _ in
            let call = execution.call
            executed.append(try call.parameters()["command"] ?? "")
            try await Task.sleep(for: .seconds(5)); throw CancellationError()
        }
        XCTAssertTrue(model.send("查询"))
        try await wait { model.active?.messages.filter { $0.toolRecord != nil }.count == 3 }
        model.stop(); try await Task.sleep(for: .milliseconds(30))
        let records = model.active!.messages.compactMap(\.toolRecord)
        XCTAssertEqual(executed, ["pwd"]); XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(records[1].state, "已取消 · 未执行"); XCTAssertEqual(records[2].state, "已取消 · 未执行")
        XCTAssertEqual(records[2].command, "df -h ."); XCTAssertNotNil(records[2].arguments)
        XCTAssertNil(records[2].executedCommand); XCTAssertNil(records[2].exitCode)
        XCTAssertFalse(model.active!.messages.contains { $0.status == .streaming }); XCTAssertFalse(model.isGenerating)
    }
    func testDecliningFirstStepCancelsRemainingBatchWithoutAnotherModelRequest() async throws {
        let (model, transport) = try await fixture(); var executed = 0
        model.agentMode = .confirm
        model.toolExecutor = { execution, _ in
            let call = execution.call, root = execution.directory
            XCTAssertTrue(execution.requiresConfirmation); executed += 1
            return .init(name: call.name, command: "pwd", directory: root, state: "已拒绝 · 未执行", approvalDenied: true)
        }
        XCTAssertTrue(model.send("查询")); try await wait { !model.isGenerating }
        XCTAssertEqual(executed, 1); XCTAssertEqual(transport.requests.count, 1)
        let records = model.active!.messages.compactMap(\.toolRecord)
        XCTAssertEqual(records.count, 3); XCTAssertEqual(records[1].state, "已取消 · 未执行"); XCTAssertEqual(records[2].state, "已取消 · 未执行")
        XCTAssertFalse(model.active!.messages.contains { $0.status == .streaming })
    }
    func testRestoredQueueReportsUncertaintyInsteadOfPretendingItNeverRan() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stream-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIHistoryStore(directory: directory, vault: TestAIVault())
        var conversation = AIConversation(profileID: nil, endpoint: "fixture", title: "queue")
        var pending = AIMessage(role: .assistant, text: "", status: .streaming)
        pending.toolRecord = .init(name: "run_readonly_command", command: "pwd", directory: "/tmp", state: "等待执行")
        conversation.messages = [pending]; try await store.save(conversation)
        let restored = try await store.load(conversation.id)
        XCTAssertEqual(restored.messages[0].status, .interrupted)
        XCTAssertTrue(restored.messages[0].toolRecord?.state.contains("需核验") == true)
        XCTAssertFalse(restored.messages[0].toolRecord?.state.contains("未执行") == true)
    }
    func testFailedToolKeepsCommandAndArgumentsInsteadOfLosingItsExecutionDetails() async throws {
        let (model, _) = try await fixture()
        model.toolExecutor = { execution, _ in
            let call = execution.call, root = execution.directory
            if try call.parameters()["command"] == "pwd" { throw AIError.toolDenied("FIXTURE_DENIED") }
            return .init(name: call.name, command: "", directory: root, state: "完成", output: "fixture")
        }
        XCTAssertTrue(model.send("查询")); try await wait { !model.isGenerating }
        let records = model.active!.messages.compactMap(\.toolRecord)
        XCTAssertEqual(records.map(\.command), BatchStreamTransport.commands)
        XCTAssertEqual(records.first?.state, "失败或拒绝"); XCTAssertEqual(records.first?.callID, "batch-0")
        XCTAssertTrue(records.first?.output.contains("FIXTURE_DENIED") == true)
        XCTAssertNotNil(records.first?.arguments); XCTAssertNil(records.first?.exitCode); XCTAssertNil(records.first?.executedCommand)
    }
    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate()); if !predicate() { throw AIError.incompleteResponse }
    }
    private func fixture() async throws -> (AIAssistantModel, BatchStreamTransport) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stream-model-" + UUID().uuidString)
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let transport = BatchStreamTransport(), model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "fixture", context: "")); model.selectRuntime(false)
        try model.confirmDirectory("/tmp")
        addTeardownBlock { @MainActor in model.stopAll(); await model.flush(); try? FileManager.default.removeItem(at: directory) }
        return (model, transport)
    }
}

@MainActor private final class StreamingDocument: NSView { override var isFlipped: Bool { true } }
private final class BatchStreamTransport: AIHTTPTransport, @unchecked Sendable {
    static let commands = ["pwd", "uname -s", "df -h ."]
    private let lock = NSLock(); private var bodies: [Data] = []
    var requests: [Data] { lock.withLock { bodies } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        let count = lock.withLock { bodies.append(request.httpBody ?? Data()); return bodies.count }
        return AsyncThrowingStream { continuation in
            let output: [[String: Any]] = count == 1 ? Self.commands.enumerated().map { index, command in
                ["type": "function_call", "call_id": "batch-\(index)", "name": "run_readonly_command", "arguments": String(decoding: try! JSONSerialization.data(withJSONObject: ["command": command]), as: UTF8.self)]
            } : [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "全部查询完成"]]]]
            continuation.yield(.response(status: 200, contentType: "application/json"))
            continuation.yield(.data(try! JSONSerialization.data(withJSONObject: ["status": "completed", "output": output]))); continuation.finish()
        }
    }
}
