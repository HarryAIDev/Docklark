import AppKit
import XCTest
import SessionCore
@testable import Docklark

private final class AgentFixtureTransport: AIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let requestedTool: String
    private let arguments: String
    init(tool: String = "get_disk_usage", arguments: String = "{}") { requestedTool = tool; self.arguments = arguments }
    private var requests: [URLRequest] = []
    var bodies: [Data] { lock.withLock { requests.compactMap(\.httpBody) } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        let count = lock.withLock { requests.append(request); return requests.count }
        return AsyncThrowingStream { continuation in
            continuation.yield(.response(status: 200, contentType: "application/json"))
            let first = String(decoding: try! JSONSerialization.data(withJSONObject: ["status": "completed", "output": [
                ["type": "reasoning", "id": "r", "encrypted_content": "opaque-signed-state"],
                ["type": "function_call", "call_id": "c", "name": requestedTool, "arguments": arguments]
            ]]), as: UTF8.self)
            let last = #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"根据实际查询，磁盘正常。"}]}]}"#
            continuation.yield(.data(Data((count == 1 ? first : last).utf8))); continuation.finish()
        }
    }
}

private final class VerificationFixtureTransport: AIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [Data] = []
    var bodies: [Data] { lock.withLock { requests } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        let count = lock.withLock { requests.append(request.httpBody ?? Data()); return requests.count }
        let output: [[String: Any]]
        if count == 1 || count == 3 {
            output = [["type": "function_call", "call_id": count == 1 ? "write" : "verify", "name": count == 1 ? "propose_command" : "read_text", "arguments": count == 1 ? #"{"command":"printf test > fixture.txt","purpose":"isolated test"}"# : #"{"path":"fixture.txt"}"#]]
        } else {
            output = [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": count == 2 ? "等待您确认执行。" : "已读取并核验测试内容。"]]]]
        }
        let data = try! JSONSerialization.data(withJSONObject: ["status": "completed", "output": output])
        return AsyncThrowingStream { continuation in continuation.yield(.response(status: 200, contentType: "application/json")); continuation.yield(.data(data)); continuation.finish() }
    }
}

@MainActor
final class AIAgentWorkflowTests: XCTestCase {
    func testNewConversationReleasesExistingTaskOnTheSameTerminal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-new-chat-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let transport = ControlledAITransport(), model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture-host")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "fixture", context: ""))
        let old = try XCTUnwrap(model.activeID)
        XCTAssertTrue(model.send("说明如何检查资源，本轮不执行"))
        let deadline = Date().addingTimeInterval(3)
        while transport.count == 0 && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(transport.count, 1)
        model.newConversation()
        XCTAssertNotEqual(model.activeID, old); XCTAssertFalse(model.isGenerating)
        await model.flush()
        let previous = try await store.history.load(old)
        XCTAssertEqual(previous.messages.last?.status, .interrupted)
    }
    func testComprehensiveQueryExecutesNineCallsAfterStreamingPreambleThenSummarizes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-comprehensive-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let transport = ComprehensiveQueryTransport()
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture-host")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "fixture", context: ""))
        try model.confirmDirectory("/tmp")
        var executed: [String] = [], starts = 0
        model.onTaskStarting = { bound in XCTAssertEqual(bound, target); starts += 1 }
        model.toolExecutor = { execution, bound in
            let call = execution.call, root = execution.directory
            XCTAssertEqual(bound, target); XCTAssertEqual(root, "/tmp"); executed.append(call.name)
            return .init(name: call.name, command: "fixture read-only query", directory: root, state: "完成 · exit 0 · 当前终端", output: "ACTUAL_" + call.name)
        }
        XCTAssertTrue(model.send("帮我详细检查这台机器的系统状态，各个方面。"))
        let deadline = Date().addingTimeInterval(5)
        while model.isGenerating && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isGenerating); XCTAssertEqual(starts, 1)
        XCTAssertEqual(executed, ComprehensiveQueryTransport.names)
        XCTAssertEqual(model.active?.messages.last?.text, "九项只读查询已完成，并已汇总真实结果。")
        XCTAssertEqual(model.active?.messages.last?.status, .complete); XCTAssertTrue(model.notice.isEmpty, model.notice)
        XCTAssertEqual(transport.requests.count, 2)
        let next = String(decoding: try XCTUnwrap(transport.requests.last), as: UTF8.self)
        for name in ComprehensiveQueryTransport.names { XCTAssertTrue(next.contains("ACTUAL_" + name)) }
        await model.flush()
    }
    func testApprovedWriteContinuesRequestedVerificationWithoutRepeatingMutation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-verify-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-5-mini"
        try await store.save(provider, credentials: .init(apiKey: "fixture-api-credential"), makeDefault: true)
        let transport = VerificationFixtureTransport(), model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture-host")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "fixture", context: "")); try model.confirmDirectory("/tmp")
        var executed: [String] = []
        model.toolExecutor = { execution, _ in
            let call = execution.call, root = execution.directory
            XCTAssertEqual(execution.requiresConfirmation, call.name == "propose_command")
            executed.append(call.name)
            return .init(name: call.name, command: "fixture", directory: root, state: "完成 · exit 0 · 当前终端", output: call.name == "read_text" ? "test" : "")
        }
        XCTAssertTrue(model.send("创建测试文件，并读取核验内容"))
        let deadline = Date().addingTimeInterval(5)
        while model.isGenerating && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isGenerating); XCTAssertEqual(executed, ["propose_command", "read_text"])
        XCTAssertEqual(transport.bodies.count, 4); XCTAssertEqual(model.active?.messages.last?.text, "已读取并核验测试内容。")
        XCTAssertTrue(String(decoding: transport.bodies[1], as: UTF8.self).contains("confirmation is not pending"))
        XCTAssertFalse(model.active!.messages.contains { $0.text == "等待您确认执行。" }); await model.flush()
    }
    func testTrustedToolAndCodeBlockSkipApprovalWithoutClaimingUserApproval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-trust-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-5-mini"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let transport = AgentFixtureTransport(tool: "propose_command", arguments: #"{"command":"printf test > fixture.txt","purpose":"test"}"#)
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture-host")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "fixture", context: ""))
        try model.confirmDirectory("/tmp")
        var confirmations: [Bool] = [], states: [String] = []
        model.toolExecutor = { [weak model] execution, _ in
            confirmations.append(execution.requiresConfirmation)
            states.append(model?.active?.messages.last?.toolRecord?.state ?? "")
            return .init(name: execution.call.name, command: execution.displayCommand, directory: execution.directory, state: "完成 · exit 0")
        }
        func finish() async throws {
            let deadline = Date().addingTimeInterval(4)
            while model.isGenerating && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.isGenerating)
        }
        model.agentMode = .trusted
        XCTAssertTrue(model.send("创建测试文件"))
        try await finish()
        let body = String(decoding: try XCTUnwrap(transport.bodies.last), as: UTF8.self)
        XCTAssertTrue(body.contains("without an approval prompt"))
        XCTAssertFalse(body.contains("Approval: granted")); XCTAssertFalse(body.contains("Never executes without approval"))
        XCTAssertTrue(body.contains("confirmation is not pending"))
        model.retryLastQuestion()
        XCTAssertFalse(model.isGenerating); XCTAssertTrue(model.notice.contains("不能一键重放"))
        let old = AITerminalTarget(workspaceID: target.workspaceID, sessionID: target.sessionID, generation: UUID(), endpoint: target.endpoint)
        for (mode, origin) in [(AIAgentMode.trusted, target), (.trusted, old), (.confirm, target), (.readOnly, target), (.suggest, target)] {
            model.agentMode = mode
            model.executeCommand("printf test > example.txt", target: target, directory: "/tmp", sourceTarget: origin)
            try await finish()
        }
        XCTAssertEqual(confirmations, [false, false, true, true, true, true])
        XCTAssertEqual(states, ["执行中", "执行中", "等待确认", "等待确认", "等待确认", "等待确认"])
        model.agentMode = .readOnly
        model.executeCommand("grep -iaE 'sdk version|firmware' out.log | tail -6", target: target, directory: "/tmp", sourceTarget: target)
        try await finish()
        XCTAssertEqual(confirmations.last, false)
        XCTAssertEqual(states.last, "执行中")
        XCTAssertEqual(model.active?.messages.last?.toolRecord?.isReadOnly, true)
        await model.flush()
    }
    func testToolResultsAreReplayedAndModelsSwitchWithoutCredentialRotation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-workflow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-5-mini"
        try await store.save(provider, credentials: .init(apiKey: "fake-secret"), makeDefault: true)
        let saved = try XCTUnwrap(store.configuration.providers.first)
        let transport = AgentFixtureTransport(), model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "entry-host")
        model.follow(.init(target: target, profileID: nil, endpoint: "entry-host", title: "test", context: "entry"))
        try model.confirmDirectory("/tmp")
        var count = 0
        model.toolExecutor = { execution, bound in
            let call = execution.call, root = execution.directory
            XCTAssertEqual(bound, target); XCTAssertEqual(root, "/tmp"); XCTAssertEqual(call.name, "get_disk_usage"); count += 1
            return .init(name: call.name, command: "df -Pk", directory: root, state: "完成", output: "ACTUAL_CAPACITY_RESULT")
        }
        XCTAssertTrue(model.send("查磁盘"))
        model.selectModel(providerID: provider.id, model: "different")
        XCTAssertEqual(model.provider?.model, "gpt-5-mini")
        let deadline = Date().addingTimeInterval(5)
        while model.isGenerating && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isGenerating); XCTAssertEqual(count, 1)
        XCTAssertEqual(model.active?.messages.last?.status, .complete)
        let continuation = String(decoding: try XCTUnwrap(transport.bodies.last), as: UTF8.self)
        XCTAssertTrue(continuation.contains("ACTUAL_CAPACITY_RESULT")); XCTAssertTrue(continuation.contains("opaque-signed-state"))
        XCTAssertTrue(model.active?.messages.contains(where: { $0.toolRecord?.output == "ACTUAL_CAPACITY_RESULT" }) == true)
        model.selectModel(providerID: provider.id, model: "another-chat-model")
        XCTAssertEqual(model.provider?.model, "another-chat-model"); XCTAssertEqual(store.configuration.providers.first?.secretReference, saved.secretReference)
        XCTAssertEqual(model.active?.selectedModel, "another-chat-model")
        let receiptIDs = Set(model.active!.messages.filter { $0.toolRecord != nil }.map(\.id))
        model.retryLastQuestion(); XCTAssertTrue(model.isGenerating)
        let retryDeadline = Date().addingTimeInterval(5)
        while model.isGenerating && Date() < retryDeadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isGenerating)
        XCTAssertTrue(receiptIDs.isSubset(of: Set(model.active!.messages.map(\.id))))
        await model.flush()
        let restored = try await store.history.load(XCTUnwrap(model.activeID))
        XCTAssertEqual(restored.selectedModel, "another-chat-model"); XCTAssertNotNil(restored.messages.first(where: { $0.toolRecord != nil }))
    }
    func testReconnectClearsConfirmedDirectoryAndStaleTargetCannotExecute() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-reconnect-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AIAssistantModel(store: AIStore(directory: directory, vault: TestAIVault()))
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")), allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        defer { workspace.window?.close() }
        let target = AITerminalTarget(workspaceID: workspace.workspaceID, sessionID: UUID(), generation: UUID(), endpoint: "host")
        model.follow(.init(target: target, profileID: nil, endpoint: "host", title: "test", context: "")); try model.confirmDirectory("/tmp")
        let reconnected = AITerminalTarget(workspaceID: target.workspaceID, sessionID: target.sessionID, generation: UUID(), endpoint: "host")
        model.follow(.init(target: reconnected, profileID: nil, endpoint: "host", title: "test", context: ""))
        XCTAssertNil(model.confirmedDirectory)
        let execution = try AIToolExecution(.init(id: "c", name: "get_environment", arguments: "{}"), directory: "/tmp", mode: .trusted)
        do { _ = try await AIRemoteExecutor(workspace: workspace).execute(execution, target: target); XCTFail("Stale session must be denied") }
        catch { XCTAssertTrue(error.localizedDescription.contains("会话")) }
    }
}

private final class ComprehensiveQueryTransport: AIHTTPTransport, @unchecked Sendable {
    static let names = ["get_environment", "get_resources", "get_disk_usage", "get_processes", "get_services", "get_listening_ports", "get_network", "get_containers", "run_readonly_command"]
    private let lock = NSLock()
    private var bodies: [Data] = []
    var requests: [Data] { lock.withLock { bodies } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        let count = lock.withLock { bodies.append(request.httpBody ?? Data()); return bodies.count }
        return AsyncThrowingStream { continuation in
            continuation.yield(.response(status: 200, contentType: "text/event-stream"))
            let preamble = count == 1 ? "我会查询主机、CPU、内存、磁盘、服务和网络。" : "九项只读查询已完成，并已汇总真实结果。"
            var output: [[String: Any]] = [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": preamble]]]]
            if count == 1 {
                output += Self.names.enumerated().map { index, name in
                    ["type": "function_call", "call_id": "query-\(index)", "name": name, "arguments": name == "run_readonly_command" ? #"{"command":"uptime"}"# : "{}"]
                }
            }
            let events: [[String: Any]] = [["type": "response.output_text.delta", "delta": preamble], ["type": "response.completed", "response": ["status": "completed", "output": output]]]
            for event in events {
                let data = try! JSONSerialization.data(withJSONObject: event)
                continuation.yield(.data(Data("data: ".utf8) + data + Data("\n\n".utf8)))
            }
            continuation.finish()
        }
    }
}

extension AIAgentWorkflowTests {
    func testStructuredResourceSnapshotUsesRawUnitsAndIncludesStaleState() throws {
        let fixture = Data("""
        DOCKLARK_METRICS_V1
        host test
        cpu 1 2 3 4
        btime 1
        MemTotal: 1000 kB
        MemFree: 100 kB
        MemAvailable: 400 kB
        SwapTotal: 0 kB
        SwapFree: 0 kB
        load 1 2 3
        uptime 100
        cores 1
        DOCKLARK_METRICS_END
        DOCKLARK_EXT_V1
        fs\t/dev/test\t1000\t500\t44\t0\t/
        fsused\t/\t400
        DOCKLARK_EXT_END
        """.utf8)
        var presentation = ResourceMonitorPresentation(); presentation.sample = try RemoteMetricsSample.parse(fixture)
        presentation.isStale = true; presentation.updatedAt = Date(timeIntervalSince1970: 100)
        let snapshot = presentation.aiSnapshot(endpoint: "test-host")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snapshot.utf8)) as? [String: Any])
        XCTAssertEqual(json["memoryTotalKiB"] as? Int, 1000); XCTAssertEqual(json["stale"] as? Bool, true)
        XCTAssertTrue(json["cpuPercent"] is NSNull); XCTAssertEqual(json["target"] as? String, "test-host")
        let filesystem = try XCTUnwrap((json["filesystems"] as? [[String: Any]])?.first)
        XCTAssertEqual(filesystem["usedKiB"] as? Int, 400); XCTAssertEqual(filesystem["reservedKiB"] as? Int, 100)
    }
}

extension AIAgentWorkflowTests {
    func testRejectedCommandPreservesProposalAndEndsTurnWithoutModelReconfirmation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-denial-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-5-mini"
        try await store.save(provider, credentials: .init(apiKey: "fixture-api-credential"), makeDefault: true)
        let transport = AgentFixtureTransport(tool: "propose_command", arguments: #"{"command":"mkdir /tmp/isolated-fixture","purpose":"test"}"#)
        let model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture-host")
        model.follow(.init(target: target, profileID: nil, endpoint: "fixture-host", title: "fixture", context: ""))
        try model.confirmDirectory("/tmp")
        model.toolExecutor = { execution, _ in
            let call = execution.call, root = execution.directory
            XCTAssertEqual(call.name, "propose_command")
            return AIToolRecord(name: call.name, command: try call.parameters()["command"] ?? "", directory: root,
                state: "已拒绝 · 未执行", output: "用户拒绝执行此命令。", approvalDenied: true)
        }
        XCTAssertTrue(model.send("创建隔离测试目录"))
        let deadline = Date().addingTimeInterval(3)
        while model.isGenerating && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isGenerating); XCTAssertEqual(transport.bodies.count, 1, "A refusal must not be sent back to the model for another confirmation")
        XCTAssertTrue(model.notice.contains("本轮已结束"))
        let receipt = try XCTUnwrap(model.active?.messages.last?.toolRecord)
        XCTAssertEqual(receipt.approvalDenied, true); XCTAssertEqual(receipt.command, "mkdir /tmp/isolated-fixture")
        model.retryLastQuestion()
        XCTAssertFalse(model.isGenerating); XCTAssertEqual(transport.bodies.count, 1)
        XCTAssertTrue(model.notice.contains("不能一键重放"))
        await model.flush()
        let restored = try await store.history.load(XCTUnwrap(model.activeID))
        XCTAssertEqual(restored.messages.last?.toolRecord?.approvalDenied, true)
    }
}

extension AIAgentWorkflowTests {
    func testAutomaticDirectoryIsCapturedBeforeRequestAndPinnedAcrossTabChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-auto-directory-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-5-mini"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let transport = AgentFixtureTransport(), model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "first-host")
        let snapshot = AIEnvironmentSnapshot(target: target, profileID: nil, endpoint: target.endpoint, title: "first", context: "entry")
        model.follow(snapshot); let original = try XCTUnwrap(model.activeID)
        var queries = 0
        model.directoryResolver = { bound in
            XCTAssertEqual(bound, target)
            try await Task.sleep(for: .milliseconds(30))
            return .init(directory: "/tmp/中文 project", hostname: "first-host", username: "demo", process: "bash", pid: 42, tty: 1)
        }
        model.toolExecutor = { execution, bound in
            let root = execution.directory
            XCTAssertEqual(bound, target); XCTAssertEqual(root, "/tmp/中文 project"); XCTAssertFalse(execution.requiresConfirmation); queries += 1
            return .init(name: "get_disk_usage", command: "df -Pk", directory: root, state: "完成", output: "ACTUAL_RESULT")
        }
        XCTAssertTrue(model.send("查一下当前目录和磁盘"))
        let other = AITerminalTarget(workspaceID: target.workspaceID, sessionID: UUID(), generation: UUID(), endpoint: "other-host")
        model.follow(.init(target: other, profileID: nil, endpoint: other.endpoint, title: "other", context: ""))
        let deadline = Date().addingTimeInterval(5)
        while queries == 0 || model.conversations[original]?.messages.last?.status != .complete {
            guard Date() < deadline else { XCTFail("Bound task did not finish"); break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(queries, 1); XCTAssertTrue(model.active?.messages.isEmpty == true); XCTAssertNil(model.confirmedDirectory)
        model.follow(snapshot); XCTAssertEqual(model.confirmedDirectory, "/tmp/中文 project")
        XCTAssertTrue(model.active?.messages.contains { $0.toolRecord?.name == "get_terminal_context" && $0.toolRecord?.directory == "/tmp/中文 project" } == true)
        XCTAssertTrue(String(decoding: try XCTUnwrap(transport.bodies.first), as: UTF8.self).contains("中文 project"))
        await model.flush()
    }
    func testFailedDirectoryProbeDoesNotGuessLoginDirectoryOrSendAPIRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-directory-failure-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-5-mini"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let transport = AgentFixtureTransport(), model = AIAssistantModel(store: store, client: AIClient(transport: transport))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "nested-host")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "nested", context: ""))
        model.directoryResolver = { _ in throw AIError.toolDenied("Nested SSH") }
        model.toolExecutor = { _, _ in XCTFail("Unverified target must not execute"); throw CancellationError() }
        XCTAssertTrue(model.send("列出当前目录"))
        let deadline = Date().addingTimeInterval(5)
        while model.isGenerating && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(transport.bodies.count, 0); XCTAssertNil(model.confirmedDirectory)
        XCTAssertTrue(model.notice.contains("无法定位")); XCTAssertEqual(model.active?.messages.last?.status, .failed)
        await model.flush()
    }
    func testFixedDirectoryAndPermissionModeAreCapturedForEachTask() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-fixed-directory-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-5-mini"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let model = AIAssistantModel(store: store, client: AIClient(transport: AgentFixtureTransport()))
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixed-host")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "fixed", context: ""))
        try model.confirmDirectory("/srv/project"); model.agentMode = .confirm
        model.directoryResolver = { _ in XCTFail("Fixed scope must not be replaced by cwd"); throw CancellationError() }
        var executed = false
        model.toolExecutor = { execution, _ in
            let root = execution.directory
            XCTAssertEqual(root, "/srv/project"); XCTAssertTrue(execution.requiresConfirmation); executed = true
            return .init(name: "get_disk_usage", command: "df -Pk", directory: root, state: "完成", output: "OK")
        }
        XCTAssertTrue(model.send("查磁盘")); model.agentMode = .readOnly
        let deadline = Date().addingTimeInterval(5)
        while model.isGenerating && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(executed); XCTAssertTrue(model.isDirectoryFixed)
        model.followTerminalDirectory(); XCTAssertNil(model.confirmedDirectory); XCTAssertFalse(model.isDirectoryFixed)
        await model.flush()
    }
}
