import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class CodexRuntimeTests: XCTestCase {
    private func fixture(_ scenario: String = "normal") throws -> (URL, CodexPreferences) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("codex-" + scenario)
        let script = #"""
#!/usr/bin/python3
import sys,json,os,time
scenario=os.path.basename(sys.argv[0]).split('-')[-1]
logged=False
def emit(v): print(json.dumps(v),flush=True)
for line in sys.stdin:
 q=json.loads(line); method=q.get('method'); rid=q.get('id')
 if method=='initialize': emit({'id':rid,'result':{'userAgent':'docklark/fixture-version'}})
 elif method=='config/read': emit({'id':rid,'result':{'config':{'cli_auth_credentials_store':'file' if scenario=='unsafe' else 'keyring' if scenario=='keyring' else 'ephemeral'}}})
 elif method=='account/read': emit({'id':rid,'result':{'account':{'type':'chatgpt'} if logged else None}})
 elif method=='account/login/start':
  if q['params'].get('type')=='chatgpt':
   expected='cli_auth_credentials_store="ephemeral"'
   if expected not in sys.argv: emit({'id':rid,'error':{'code':-1,'message':'Non-memory credential policy'}});continue
   logged=True;emit({'id':rid,'result':{'type':'chatgpt','authUrl':'https://auth.openai.com/fixture'}});continue
  key=q['params']['apiKey']; unsafe=any(key in x for x in sys.argv) or any(key in x for x in os.environ.values())
  if unsafe: emit({'id':rid,'error':{'code':-1,'message':'Credential propagated to arguments or environment'}})
  else: emit({'id':rid,'result':{'type':'apiKey'}})
 elif method=='thread/start': emit({'id':rid,'result':{'thread':{'id':'thread-fixture'}}})
 elif method=='turn/start':
  if scenario=='failed':
   emit({'method':'turn/completed','params':{'threadId':'thread-fixture','turn':{'id':'turn-fixture','status':'failed','error':{'message':'actual turn failure'}}}})
   emit({'id':rid,'result':{'turn':{'id':'turn-fixture'}}});continue
  emit({'id':rid,'result':{'turn':{'id':'turn-fixture'}}})
  if scenario in ['modelsteer','modelold']:
   fallback=scenario=='modelold' and 'UPDATED' in q['params']['input'][0]['text']
   emit({'method':'item/agentMessage/delta','params':{'threadId':'thread-fixture','itemId':'answer','delta':'FALLBACK' if fallback else 'INITIAL'}})
   if fallback: emit({'method':'turn/completed','params':{'threadId':'thread-fixture','turn':{'id':'turn-fixture','status':'completed'}}})
   continue
  if scenario in ['stall','steer','old']: continue
  if scenario=='approval':
   emit({'id':'tool1','method':'item/tool/call','params':{'threadId':'thread-fixture','turnId':'turn-fixture','callId':'write','tool':'docklark_propose_command','arguments':{'command':'printf test > test.txt','purpose':'fixture'}}})
   continue
  for n in range(2):
   emit({'id':'tool'+str(n),'method':'item/tool/call','params':{'threadId':'thread-fixture','turnId':'turn-fixture','callId':'call'+str(n),'tool':'docklark_get_environment','arguments':{}}})
 elif rid in ['tool0','tool1']:
  if rid=='tool1':
   emit({'method':'error','params':{'threadId':'thread-fixture','willRetry':True,'error':{'message':'retryable warning'}}})
   emit({'method':'item/agentMessage/delta','params':{'threadId':'thread-fixture','itemId':'answer','delta':'实际结果'}})
   emit({'method':'item/completed','params':{'threadId':'thread-fixture','item':{'id':'answer','type':'agentMessage','text':'实际结果已确认'}}})
   emit({'method':'turn/completed','params':{'threadId':'thread-fixture','turn':{'id':'turn-fixture','status':'completed'}}})
 elif method=='turn/steer':
  if scenario in ['old','modelold']: emit({'id':rid,'error':{'code':-32601,'message':'Method not found'}});continue
  if q['params'].get('expectedTurnId')!='turn-fixture' or q['params'].get('threadId')!='thread-fixture':
   emit({'id':rid,'error':{'code':-32602,'message':'wrong target'}});continue
  emit({'id':rid,'result':{'turnId':'turn-fixture'}})
  text=q['params']['input'][0]['text']
  emit({'method':'item/agentMessage/delta','params':{'threadId':'thread-fixture','itemId':'answer','delta':text}})
  emit({'method':'turn/completed','params':{'threadId':'thread-fixture','turn':{'id':'turn-fixture','status':'completed'}}})
 elif method=='turn/interrupt': emit({'id':rid,'result':{}})
"""#
        try Data(script.utf8).write(to: path); try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        var settings = CodexPreferences(); settings.executable = path.path
        return (root, settings)
    }
    func testOfficialRPCStreamsSerialToolsAndOnlyCompletesOnTerminalTurnEvent() async throws {
        let (_, settings) = try fixture(); var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        var calls = 0, active = 0, maximum = 0, answer = ""
        try await CodexAgentRun().run(settings: settings, provider: provider, credentials: .init(apiKey: "fixture-secret"), instructions: "Fixture", input: "Fixture", tools: [AIToolPolicy.definitions[0]], onMessage: { _, text, replace, _ in answer = replace ? text : answer + text }, execute: { call in
            active += 1; maximum = max(maximum, active); calls += 1
            try await Task.sleep(for: .milliseconds(30)); active -= 1
            XCTAssertEqual(call.name, "get_environment")
            return .init(name: call.name, command: "fixture", directory: "/fixture", state: "完成 · exit 0", output: "fixture")
        })
        XCTAssertEqual(calls, 2); XCTAssertEqual(maximum, 1); XCTAssertEqual(answer, "实际结果已确认")
    }
    func testCodexUsesTheSameCommandApprovalModeAsTheBuiltinAssistant() async throws {
        let (root, settings) = try fixture("approval")
        let store = AIStore(directory: root.appendingPathComponent("AI"), vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        try await store.save(provider, credentials: .init(apiKey: "fixture-key"), makeDefault: true)
        let model = AIAssistantModel(store: store, codexPreferences: { settings })
        let target = AITerminalTarget(workspaceID: UUID(), sessionID: UUID(), generation: UUID(), endpoint: "fixture")
        model.follow(.init(target: target, profileID: nil, endpoint: target.endpoint, title: "fixture", context: ""))
        model.selectRuntime(true); try model.confirmDirectory("/tmp")
        var approvals: [Bool] = []
        model.toolExecutor = { execution, bound in
            XCTAssertEqual(bound, target); XCTAssertEqual(execution.call.name, "propose_command")
            approvals.append(execution.requiresConfirmation)
            return .init(name: execution.call.name, command: execution.displayCommand, directory: execution.directory, state: "完成")
        }
        for mode in [AIAgentMode.confirm, .readOnly, .trusted] {
            model.agentMode = mode
            XCTAssertTrue(model.send("测试写入"))
            let end = Date().addingTimeInterval(5)
            while model.isGenerating, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.isGenerating); XCTAssertEqual(model.active?.messages.last?.text, "实际结果已确认", model.notice)
        }
        XCTAssertEqual(approvals, [true, true, false])
        await model.flush()
    }
    func testEarlyFailedTurnIsNotReportedAsSuccessfulInitialization() async throws {
        let (_, settings) = try fixture("failed"); var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        do {
            try await CodexAgentRun().run(settings: settings, provider: provider, credentials: .init(apiKey: "fixture-secret"), instructions: "Fixture", input: "Fixture", tools: [], onMessage: { _, _, _, _ in }, execute: { _ in throw AIError.invalidCommand })
            XCTFail("A failed terminal turn cannot succeed")
        } catch { XCTAssertTrue(error.localizedDescription.contains("actual turn failure")) }
    }
    func testStopCancelsRuntimeWithoutWaitingForItsMissingCompletionEvent() async throws {
        let (_, settings) = try fixture("stall"); var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        let task = Task { try await CodexAgentRun().run(settings: settings, provider: provider, credentials: .init(apiKey: "fixture-secret"), instructions: "Fixture", input: "Fixture", tools: [], onMessage: { _, _, _, _ in }, execute: { _ in throw AIError.invalidCommand }) }
        try await Task.sleep(for: .milliseconds(250)); task.cancel()
        do { try await task.value; XCTFail("Cancellation must not succeed") } catch is CancellationError {} catch { XCTFail("Unexpected \(error)") }
    }
    func testRefusesPlaintextCredentialPolicyBeforeSendingKey() async throws {
        let (_, settings) = try fixture("unsafe"); var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        do {
            try await CodexAgentRun().run(settings: settings, provider: provider, credentials: .init(apiKey: "fixture-secret"), instructions: "Fixture", input: "Fixture", tools: [], onMessage: { _, _, _, _ in }, execute: { _ in XCTFail("No tool should run"); throw AIError.invalidCommand })
            XCTFail("Plaintext storage must not receive credentials")
        } catch { XCTAssertTrue(error.localizedDescription.contains("凭据存储策略")) }
    }
    func testUnadvertisedToolsCannotReachTheHostExecutor() async throws {
        let (_, settings) = try fixture(); var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        var executions = 0
        try await CodexAgentRun().run(settings: settings, provider: provider, credentials: .init(apiKey: "fixture-secret"), instructions: "Fixture", input: "Fixture", tools: [], onMessage: { _, _, _, _ in }, execute: { _ in executions += 1; throw AIError.invalidCommand })
        XCTAssertEqual(executions, 0)
    }
    func testChatGPTMemorySessionSurvivesLeaseChangesAndStopsOnClose() async throws {
        let (_, original) = try fixture(); var settings = original; settings.authMode = "chatgpt"
        let session = CodexAccountSession(); defer { session.close() }
        let login = try await session.acquire(settings: settings)
        _ = try await login.client.request("account/login/start", ["type": "chatgpt"])
        session.release(login)
        let turn = try await session.acquire(settings: settings)
        XCTAssertTrue(turn.client === login.client)
        let account = try await turn.client.request("account/read", [:])
        XCTAssertNotNil(account["account"] as? [String: Any])
        session.release(turn); session.close()
        let restarted = try await session.acquire(settings: settings)
        XCTAssertFalse(restarted.client === login.client)
        let empty = try await restarted.client.request("account/read", [:])
        XCTAssertNil(empty["account"] as? [String: Any]); session.release(restarted)
    }
    func testClosingRuntimeReleasesCallbacksAndTheirCredentialOwner() {
        var client: CodexRPCClient? = CodexRPCClient(secrets: ["fixture-memory-only-secret"])
        weak var released = client
        client?.onNotification = { [held = client!] _, _ in _ = held.running }
        client?.close(); client = nil
        XCTAssertNil(released)
    }
    func testChatGPTRejectsOSCredentialPolicyBeforeLogin() async throws {
        let (_, original) = try fixture("keyring"); var settings = original; settings.authMode = "chatgpt"
        let session = CodexAccountSession(); defer { session.close() }
        do { _ = try await session.acquire(settings: settings); XCTFail("OS credential storage must be rejected") }
        catch { XCTAssertTrue(error.localizedDescription.contains("凭据存储策略")) }
    }
    func testCanceledQueuedRequestPreservesChatGPTLoginAndActiveCallbacks() async throws {
        let (_, original) = try fixture(); var settings = original; settings.authMode = "chatgpt"
        let session = CodexAccountSession(); defer { session.close() }
        let login = try await session.acquire(settings: settings)
        _ = try await login.client.request("account/login/start", ["type": "chatgpt"])
        let waiting = Task { try await session.acquire(settings: settings) }
        await Task.yield(); waiting.cancel(); session.release(login)
        do { _ = try await waiting.value; XCTFail() } catch is CancellationError {}
        let next = try await session.acquire(settings: settings)
        defer { session.release(next) }
        XCTAssertTrue(next.client === login.client)
        let account = try await next.client.request("account/read", [:])
        XCTAssertNotNil(account["account"] as? [String: Any])
    }

    func testOfficialSteerAddsInputToTheExpectedActiveTurn() async throws {
        let (_, settings) = try fixture("steer")
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        let runner = CodexAgentRun(); var answer = "", submission: Task<Void, Error>?
        runner.onReady = {
            guard runner.canSteer, submission == nil else { return }
            runner.prepareSteering()
            submission = Task { try await runner.steer("后续只检查数据盘") }
        }
        defer { runner.onReady = nil }
        try await runner.run(settings: settings, provider: provider, credentials: .init(apiKey: "fixture-secret"), instructions: "fixture", input: "查询磁盘",
                             tools: [], onMessage: { _, text, _, _ in answer += text }, execute: { _ in throw AIError.invalidCommand })
        try await submission?.value
        XCTAssertEqual(answer, "后续只检查数据盘")
    }
    func testOldRuntimeReportsUnsupportedWithoutPretendingInputWasAccepted() async throws {
        let (_, settings) = try fixture("old")
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
        let runner = CodexAgentRun(); var submission: Task<Void, Error>?
        runner.onReady = {
            guard runner.canSteer, submission == nil else { return }
            submission = Task { try await runner.steer("补充") }
        }
        let task = Task { try await runner.run(settings: settings, provider: provider, credentials: .init(apiKey: "fixture-secret"), instructions: "fixture", input: "查询", tools: [], onMessage: { _, _, _, _ in }, execute: { _ in throw AIError.invalidCommand }) }
        defer { task.cancel(); runner.onReady = nil }
        let end = Date().addingTimeInterval(3)
        while submission == nil, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        let sending = try XCTUnwrap(submission)
        do { try await sending.value; XCTFail("Old runtimes must use the explicit fallback") }
        catch { XCTAssertEqual(error as? AISteeringError, .unsupported) }
        task.cancel(); _ = try? await task.value
    }

    func testModelDeliversNativeCodexInputAndFallsBackForOldRuntime() async throws {
        for old in [false, true] {
            let (root, settings) = try fixture(old ? "modelold" : "modelsteer")
            let store = AIStore(directory: root.appendingPathComponent("AI"), vault: TestAIVault())
            var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"
            try await store.save(provider, credentials: .init(apiKey: "fixture-key"), makeDefault: true)
            let model = AIAssistantModel(store: store, codexPreferences: { settings })
            model.follow(.init(target: nil, profileID: nil, endpoint: "", title: "fixture", context: "")); model.selectRuntime(true)
            XCTAssertTrue(model.send("ORIGINAL"))
            let end = Date().addingTimeInterval(5)
            while model.active?.messages.last?.text != "INITIAL", Date() < end { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(model.active?.messages.last?.text, "INITIAL")
            XCTAssertTrue(model.send("UPDATED"))
            while model.isGenerating, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.isGenerating); XCTAssertEqual(model.active?.messages.compactMap(\.delivery), [.sent])
            XCTAssertEqual(model.active?.messages.last?.text, old ? "FALLBACK" : "UPDATED")
            model.stopAll(); await model.flush()
        }
    }

    func testRealInstalledCodexWithSavedKeyAndHostTool() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_LIVE_CODEX"] == "1", "Opt-in real Codex inference; ordinary tests never read credentials")
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Docklark/AI")
        let store = AIStore(directory: directory)
        var provider = try XCTUnwrap(store.configuration.providers.first { $0.kind == .openAIResponses && URL(string: $0.baseURL)?.host == "api.openai.com" })
        provider.model = "gpt-6.1-terra"; let credentials = try await store.credentials(for: provider)
        var calls = 0, answer = ""
        let runner = CodexAgentRun()
        let task = Task {
            try await runner.run(settings: CodexPreferences(), provider: provider, credentials: credentials, instructions: "This is a controlled integration test. Call docklark_get_environment exactly once, then report its returned marker. Do not use any other tools. The tool returns fixture data, not a live server.", input: "Read the test environment, then include its marker in the answer.", tools: [AIToolPolicy.definitions[0]], onMessage: { _, text, replace, _ in answer = replace ? text : answer + text }, execute: { call in
                XCTAssertEqual(call.name, "get_environment"); calls += 1
                return .init(name: call.name, command: "fixture", directory: "/fixture", state: "完成 · exit 0", output: "DOCKLARK_CODEX_LIVE_TOOL_OK")
            })
        }
        let timeout = Task { try? await Task.sleep(for: .seconds(90)); if !Task.isCancelled { task.cancel() } }; defer { timeout.cancel() }
        try await task.value
        print("CODEX_EVENT_TRACE", runner.diagnosticEvents.joined(separator: "\n")); print("CODEX_SAFE_ANSWER", AIContextPolicy.redact(String(answer.prefix(400))))
        guard calls == 1, answer.contains("DOCKLARK_CODEX_LIVE_TOOL_OK") else { return XCTFail("Real Codex did not finish the requested host tool") }
        print("LIVE_CODEX_INFERENCE_AND_HOST_TOOL_PASSED")
    }
}
