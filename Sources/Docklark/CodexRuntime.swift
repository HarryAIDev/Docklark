import AppKit
import CFNetwork
import SessionCore

enum CodexRuntimeError: LocalizedError {
    case message(String)
    case rpc(Int, String)
    var errorDescription: String? { switch self { case .message(let text), .rpc(_, let text): text } }
}

struct CodexPreferences: Codable, Equatable {
    var executable = ""
    var authMode = "provider"
    var providerID: UUID?
    var model = "gpt-6.1-terra"
    var defaultAgent = false
}

@MainActor
final class CodexConfiguration {
    static let shared = CodexConfiguration()
    static let changed = Notification.Name("Docklark.CodexConfigurationChanged")
    private let defaults: UserDefaults
    private(set) var value: CodexPreferences
    var models: [String] = []
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        value = defaults.data(forKey: "Docklark.Codex.Preferences").flatMap { try? JSONDecoder().decode(CodexPreferences.self, from: $0) } ?? CodexPreferences()
    }
    func save(_ settings: CodexPreferences) {
        value = settings; defaults.set(try? JSONEncoder().encode(settings), forKey: "Docklark.Codex.Preferences")
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    static func executable(_ configured: String) -> URL? {
        let user = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = configured.isEmpty ? ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", user + "/.local/bin/codex", "/Applications/Codex.app/Contents/Resources/codex", "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"] + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/codex" } : [configured]
        return paths.first(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
    }

}

/// Newline-delimited official app-server RPC. Credentials are sent over stdin,
/// never through command arguments, environment variables, files or diagnostics.
@MainActor
final class CodexRPCClient {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private var buffer = Data()
    private var counter = 0
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var timeouts: [Int: Task<Void, Never>] = [:]
    private(set) var running = false
    private(set) var version = ""
    private let writer = DispatchQueue(label: "Docklark.Codex.Writer")
    private let secrets: [String]
    private var ownsHome = false
    private(set) var home: URL
    var onNotification: ((String, [String: Any]) -> Void)?
    var onRequest: ((Any, String, [String: Any]) -> Void)?
    var onExit: ((Error) -> Void)?
    init(home: URL? = nil, secrets: [String] = []) {
        let requested = home ?? FileManager.default.temporaryDirectory.appendingPathComponent("docklark-codex-" + UUID().uuidString)
        self.home = requested.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(requested.lastPathComponent)
        ownsHome = home == nil; self.secrets = secrets
    }
    func start(settings: CodexPreferences, provider: AIProviderConfiguration? = nil) async throws {
        guard let executable = CodexConfiguration.executable(settings.executable) else { throw CodexRuntimeError.message("未找到 Codex。请在 AI 设置的 Agent 页面检测或选择可执行文件。") }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard home.resolvingSymlinksInPath().standardizedFileURL == home.standardizedFileURL else { throw CodexRuntimeError.message("Codex 工作目录不能通过符号链接访问。") }
        let workspace = home.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var arguments = ["app-server", "--listen", "stdio://"]
        func config(_ key: String, _ value: String) { arguments += ["-c", key + "=" + value] }
        config("cli_auth_credentials_store", "\"ephemeral\"")
        for key in ["check_for_update_on_startup", "analytics.enabled", "otel.log_user_prompt", "features.shell_tool", "features.plugins", "features.multi_agent", "features.multi_agent_v2", "features.view_image", "features.shell_snapshot", "features.code_mode", "features.code_mode_only", "features.standalone_web_search"] { config(key, "false") }
        config("history.persistence", "\"none\""); config("web_search", "\"disabled\"")
        if let provider, settings.authMode != "chatgpt" {
            guard provider.kind == .openAIResponses, provider.endpointOverride.isEmpty, [.automatic, .bearer].contains(provider.authentication) else { throw CodexRuntimeError.message("Codex 需要标准 Bearer 认证的 Responses 供应商；其他协议可继续使用内置助手。") }
            _ = try provider.checkedURL(provider.baseURL)
            let quoted = String(decoding: try JSONSerialization.data(withJSONObject: provider.baseURL, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
            config("model_provider", "\"docklark\""); config("model_providers.docklark.name", "\"Docklark\"")
            config("model_providers.docklark.base_url", quoted); config("model_providers.docklark.wire_api", "\"responses\"")
            config("model_providers.docklark.requires_openai_auth", "true"); config("model_providers.docklark.supports_websockets", "false")
        }
        let allowed = ["PATH", "TMPDIR", "LANG", "LC_ALL", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy"]
        var environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
            if let value = environment[key], let url = URLComponents(string: value), url.user != nil || url.password != nil { environment[key] = nil }
        }
        // CODEX_HOME is used only as the documented child-process configuration
        // directory; the desktop app's environment and Codex account are untouched.
        environment["CODEX_HOME"] = home.path
        if environment["HTTPS_PROXY"] == nil, environment["https_proxy"] == nil,
           let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
           (settings[kCFNetworkProxiesHTTPSEnable as String] as? NSNumber)?.boolValue == true,
           let host = settings[kCFNetworkProxiesHTTPSProxy as String] as? String,
           let port = settings[kCFNetworkProxiesHTTPSPort as String] as? Int, (1...65535).contains(port) {
            var url = URLComponents(); url.scheme = "http"; url.host = host; url.port = port
            environment["HTTPS_PROXY"] = url.url?.absoluteString
        }
        process.executableURL = executable; process.arguments = arguments; process.environment = environment; process.currentDirectoryURL = workspace
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { [weak self] in if !data.isEmpty { self?.ingest(data) } }
        }
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            Task { @MainActor [weak self] in self?.exited(CodexRuntimeError.message("Codex 进程已结束（\(status)），本轮未确认完成。")) }
        }
        try process.run(); running = true
        let initialized = try await request("initialize", ["clientInfo": ["name": "docklark", "title": "Docklark", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"], "capabilities": ["experimentalApi": true]])
        version = String((initialized["userAgent"] as? String ?? "").split(separator: " ").first?.split(separator: "/").last ?? "")
        try write(["method": "initialized"])
        let effective = try await request("config/read", ["includeLayers": false])
        let credentialStore = (effective["config"] as? [String: Any])?["cli_auth_credentials_store"] as? String
        guard credentialStore == "ephemeral" else {
            throw CodexRuntimeError.message("当前 Codex 的凭据存储策略不兼容：必须使用当前运行时的内存存储。")
        }
    }
    func request(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 20) async throws -> [String: Any] {
        guard running else { throw CodexRuntimeError.message("Codex 尚未连接。") }
        counter += 1; let id = counter
        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                pending[id] = continuation
                timeouts[id] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    self?.finishRequest(id, .failure(CodexRuntimeError.message("Codex 请求等待超时，请检测运行时或重试。")))
                }
                do { try write(["id": id, "method": method, "params": params]) } catch { finishRequest(id, .failure(error)) }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.finishRequest(id, .failure(CancellationError())) } }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AIError.invalidResponse }
        return object
    }
    func respond(_ id: Any, result: [String: Any]) { try? write(["id": id, "result": result]) }
    func reject(_ id: Any, message: String) { try? write(["id": id, "error": ["code": -32601, "message": message]]) }
    private func write(_ value: [String: Any]) throws {
        guard running else { throw CancellationError() }
        var data = try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]); data.append(10)
        let handle = input.fileHandleForWriting, payload = data
        writer.async { try? handle.write(contentsOf: payload) }
    }
    private func ingest(_ data: Data) {
        guard running else { return }; buffer.append(data)
        guard buffer.count <= 16 * 1024 * 1024 else { exited(AIError.responseTooLarge); close(); return }
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline]); buffer = Data(buffer[buffer.index(after: newline)...])
            guard !line.isEmpty, let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if let method = value["method"] as? String {
                let params = value["params"] as? [String: Any] ?? [:]
                if let id = value["id"] { onRequest?(id, method, params) } else { onNotification?(method, params) }
            } else if let id = value["id"] as? Int {
                if let error = value["error"] as? [String: Any] {
                    let text = AIContextPolicy.redact(error["message"] as? String ?? "Codex 拒绝了请求。", secrets: secrets)
                    finishRequest(id, .failure(CodexRuntimeError.rpc(error["code"] as? Int ?? -1, text)))
                } else if let data = try? JSONSerialization.data(withJSONObject: value["result"] as? [String: Any] ?? [:]) { finishRequest(id, .success(data)) }
            }
        }
    }
    private func finishRequest(_ id: Int, _ result: Result<Data, Error>) {
        timeouts.removeValue(forKey: id)?.cancel(); pending.removeValue(forKey: id)?.resume(with: result)
    }
    private func exited(_ error: Error) {
        guard running else { return }; running = false
        for id in Array(pending.keys) { finishRequest(id, .failure(error)) }; onExit?(error)
    }
    func close() {
        let wasRunning = running; running = false
        onNotification = nil; onRequest = nil; onExit = nil
        output.fileHandleForReading.readabilityHandler = nil; process.terminationHandler = nil
        for id in Array(pending.keys) { finishRequest(id, .failure(CancellationError())) }
        if wasRunning, process.isRunning { process.terminate() }
        try? input.fileHandleForWriting.close(); try? output.fileHandleForReading.close()
        if ownsHome {
            let directory = home
            process.terminationHandler = { _ in try? FileManager.default.removeItem(at: directory) }
            if !process.isRunning { try? FileManager.default.removeItem(at: directory) }
        }
    }
}

@MainActor
final class CodexAgentRun {
    var onReady: (() -> Void)?
    private var pausedForSteering = false
    var canSteer: Bool { rpc != nil && turnID != nil && !finished && toolTask == nil }
    private(set) var diagnosticEvents: [String] = []
    private var rpc: CodexRPCClient?
    private var completion: CheckedContinuation<Void, Error>?
    private var threadID: String?
    private var turnID: String?
    private var finished = false
    private var finalResult: Result<Void, Error>?
    private var toolQueue: [(Any, [String: Any])] = []
    private var toolTask: Task<Void, Never>?
    private var count = 0
    private var textBytes = 0
    private var allowedTools = Set<String>()
    private var onMessage: ((String, String, Bool, Bool) -> Void)?
    private var execute: ((AIToolCall) async throws -> AIToolRecord)?
    func run(settings: CodexPreferences, provider: AIProviderConfiguration, credentials: AICredentials, instructions: String, input: String, tools: [AIToolDefinition], onMessage: @escaping (String, String, Bool, Bool) -> Void, execute: @escaping (AIToolCall) async throws -> AIToolRecord) async throws {
        self.onMessage = onMessage; self.execute = execute
        allowedTools = Set(tools.map(\.name))
        let watchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(AIToolPolicy.maximumDuration)) } catch { return }
            self?.toolTask?.cancel(); self?.finish(.failure(CodexRuntimeError.message("Codex 本轮等待超时，已有执行结果请在终端中核对。")))
        }
        defer { watchdog.cancel() }
        guard credentials.headers.isEmpty else { throw CodexRuntimeError.message("Codex 暂不使用自定义认证请求头；可使用标准 Responses 供应商。") }
        let lease = settings.authMode == "chatgpt" ? try await CodexAccountSession.shared.acquire(settings: settings) : nil
        let client = lease?.client ?? CodexRPCClient(secrets: [credentials.apiKey]); rpc = client
        defer {
            toolTask?.cancel()
            if let lease { CodexAccountSession.shared.release(lease) } else { client.close() }
            rpc = nil
        }
        try await withTaskCancellationHandler {
            if lease == nil { try await client.start(settings: settings, provider: provider) }
            if settings.authMode == "chatgpt" {
                let account = try await client.request("account/read", ["refreshToken": false])
                guard account["account"] is [String: Any] else { throw CodexRuntimeError.message("请先在 AI 设置 → Agent 中登录 ChatGPT。") }
            } else {
                guard !credentials.apiKey.isEmpty else { throw CodexRuntimeError.message("请先配置并保存 OpenAI Responses 供应商的 Key。") }
                _ = try await client.request("account/login/start", ["type": "apiKey", "apiKey": credentials.apiKey])
            }
            client.onNotification = { [weak self] method, params in self?.notification(method, params) }
            client.onRequest = { [weak self] id, method, params in
                guard let self else { return }
                if method == "item/tool/call" { toolQueue.append((id, params)); drainTools() }
                else if method.contains("requestApproval") { client.respond(id, result: ["decision": "decline"]) }
                else { client.reject(id, message: "Use the provided Docklark SSH tools. Ask clarification in an agent message.") }
            }
            client.onExit = { [weak self] error in self?.finish(.failure(error)) }
            let specs: [[String: Any]] = tools.map { tool in ["type": "function", "name": "docklark_" + tool.name, "description": tool.description, "inputSchema": ["type": "object", "properties": tool.parameters.mapValues { ["type": "string", "description": $0] }, "required": Array(tool.parameters.keys).sorted(), "additionalProperties": false]] }
            let thread = try await client.request("thread/start", ["model": provider.model, "cwd": client.home.appendingPathComponent("workspace").path, "ephemeral": true, "sandbox": "read-only", "approvalPolicy": "never", "allowProviderModelFallback": false, "dynamicTools": specs, "baseInstructions": instructions + "\nYou are integrated in Docklark. The local cwd is an empty app-owned scratch area, NOT the SSH working directory. Use only docklark_ tools for server operations. Tool names carry the docklark_ prefix. Do not use local shell, files, external agents or web tools. Native approvals are handled by docklark_propose_command; its response reports the executed result, not a pending approval."])
            guard let id = (thread["thread"] as? [String: Any])?["id"] as? String else { throw CodexRuntimeError.message("Codex 未返回有效会话。请更新运行时。") }; threadID = id
            let turn = try await client.request("turn/start", ["threadId": id, "model": provider.model, "input": [["type": "text", "text": input, "text_elements": []]]])
            turnID = (turn["turn"] as? [String: Any])?["id"] as? String
            onReady?()
            try Task.checkCancellation()
            if let finalResult { try finalResult.get() }
            else { try await withCheckedThrowingContinuation { completion = $0 } }
        } onCancel: { Task { @MainActor [weak self] in self?.cancel() } }
    }
    private func notification(_ method: String, _ params: [String: Any]) {
        if diagnosticEvents.count < 120 {
            let item = params["item"] as? [String: Any], turn = params["turn"] as? [String: Any]
            diagnosticEvents.append(String(method.prefix(80)) + " matching-thread=" + String(params["threadId"] as? String == threadID) + " item=" + String((item?["type"] as? String ?? "").prefix(40)) + " turn=" + String((turn?["status"] as? String ?? "").prefix(24)))
        }
        if let id = params["threadId"] as? String, let threadID, id != threadID { return }
        if method == "item/agentMessage/delta", let id = params["itemId"] as? String, let delta = params["delta"] as? String {
            textBytes += delta.utf8.count; guard textBytes <= 1048576 else { finish(.failure(AIError.responseTooLarge)); return }
            onMessage?(id, delta, false, false)
        } else if method == "item/completed", let item = params["item"] as? [String: Any], item["type"] as? String == "agentMessage", let id = item["id"] as? String, let text = item["text"] as? String {
            guard text.utf8.count <= 1048576 else { finish(.failure(AIError.responseTooLarge)); return }
            onMessage?(id, text, true, true)
        } else if method == "turn/completed", let turn = params["turn"] as? [String: Any] {
            let state = turn["status"] as? String
            if state == "completed" { finish(.success(())) }
            else if state == "interrupted" { finish(.failure(CancellationError())) }
            else { finish(.failure(CodexRuntimeError.message(AIContextPolicy.redact((turn["error"] as? [String: Any])?["message"] as? String ?? "Codex 本轮未完成。")))) }
        }
    }
    private func drainTools() {
        guard !pausedForSteering, toolTask == nil, !toolQueue.isEmpty, !finished, let rpc else { return }
        let (id, params) = toolQueue.removeFirst()
        toolTask = Task { [weak self] in
            guard let self else { return }
            defer { toolTask = nil; onReady?(); drainTools() }
            do {
                count += 1; guard count <= AIToolPolicy.maximumCalls else { throw AIError.toolDenied("本轮工具步骤已达上限，请查看已有结果后继续。") }
                guard let name = params["tool"] as? String, name.hasPrefix("docklark_"), let callID = params["callId"] as? String,
                      params["threadId"] as? String == threadID, let arguments = params["arguments"] as? [String: Any], let execute else { throw AIError.invalidCommand }
                let tool = String(name.dropFirst("docklark_".count)); guard allowedTools.contains(tool), AIToolPolicy.definitions.contains(where: { $0.name == tool }) else { throw AIError.invalidCommand }
                let call = AIToolCall(id: callID, name: tool, arguments: String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self))
                let result = try await execute(call); try Task.checkCancellation()
                let content = "Target directory: \(result.directory)\nStatus: \(result.state)\n" + (tool == "propose_command" && result.state.hasPrefix("完成") ? "Approval was granted; command already executed. Verify the result; do not execute it again.\n" : "") + result.output
                rpc.respond(id, result: ["contentItems": [["type": "inputText", "text": content]], "success": result.state.hasPrefix("完成")])
                if result.approvalDenied == true { cancel() }
            } catch {
                rpc.respond(id, result: ["contentItems": [["type": "inputText", "text": error is CancellationError ? "Cancelled" : error.localizedDescription]], "success": false])
                if count > AIToolPolicy.maximumCalls { cancel() }
            }
        }
    }
    private func finish(_ result: Result<Void, Error>) {
        guard !finished else { return }; finished = true; finalResult = result; completion?.resume(with: result); completion = nil
    }
    func prepareSteering() { pausedForSteering = true }
    func steer(_ text: String) async throws {
        guard canSteer, let rpc, let threadID, let turnID else { throw AISteeringError.inactive }
        // The active host command has returned. Close queued tool calls with
        // honest receipts before allowing the revised plan to run.
        let queued = toolQueue; toolQueue = []
        for (id, _) in queued {
            rpc.respond(id, result: ["contentItems": [["type": "inputText", "text": "Cancelled before execution because the user updated the task. Replan using the latest user input."]], "success": false])
        }
        do {
            let reply = try await rpc.request("turn/steer", ["threadId": threadID, "expectedTurnId": turnID, "input": [["type": "text", "text": text]]])
            guard reply["turnId"] as? String == turnID else { throw AISteeringError.uncertain }
            pausedForSteering = false; drainTools()
        } catch let error as CodexRuntimeError {
            if case .rpc(let code, let message) = error {
                if code == -32601 { throw AISteeringError.unsupported }
                if ["no active turn", "turn mismatch", "turn id mismatch"].contains(where: message.lowercased().contains) { throw AISteeringError.inactive }
            }
            throw AISteeringError.uncertain
        }
    }
    private func cancel() {
        toolTask?.cancel(); toolQueue = []
        if let rpc, let threadID, let turnID { Task { _ = try? await rpc.request("turn/interrupt", ["threadId": threadID, "turnId": turnID], timeout: 2) } }
        finish(.failure(CancellationError()))
    }
}
