import Foundation

public enum AIProtocolKind: String, Codable, CaseIterable, Sendable {
    case openAIChat, openAIResponses, anthropic, gemini, ollama
    public var title: String {
        switch self {
        case .openAIChat: "OpenAI Chat Completions"
        case .openAIResponses: "OpenAI Responses"
        case .anthropic: "Anthropic Messages"
        case .gemini: "Gemini"
        case .ollama: "Ollama"
        }
    }
    public var defaultBaseURL: String {
        switch self {
        case .openAIChat, .openAIResponses: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta"
        case .ollama: "http://localhost:11434/api"
        }
    }
}

public enum AIAuthentication: String, Codable, CaseIterable, Sendable {
    case automatic, bearer, apiKey, googleKey, custom, none
}
public enum AIChatTokenField: String, Codable, CaseIterable, Sendable { case maxTokens = "max_tokens", maxCompletionTokens = "max_completion_tokens" }

/// Contains references only. API keys and ALL extra header values belong in the vault.
public struct AIProviderConfiguration: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var brandID: String?
    public var kind: AIProtocolKind
    public var baseURL: String
    public var endpointOverride = ""
    public var model = ""
    public var secretReference = UUID()
    public var authentication = AIAuthentication.automatic
    public var authenticationHeader = ""
    public var systemPrompt = ""
    public var maxOutputTokens = 4096
    public var inputBudget = 16384
    /// Nil preserves legacy catalog access. An explicit list is the user's chat menu.
    public var enabledModels: [String]?
    public var modelContextWindows: [String: Int]?
    public var timeout: Double = 180
    public var temperature: Double?
    public var streaming = true
    public var chatTokenField = AIChatTokenField.maxTokens
    public var allowHTTP = false
    public init(name: String = "OpenAI", kind: AIProtocolKind = .openAIResponses) {
        self.name = name; self.kind = kind; baseURL = kind.defaultBaseURL
    }
    public var isGoogleCloudGemini: Bool {
        guard kind == .gemini, let host = URL(string: baseURL)?.host?.lowercased() else { return false }
        return host == "aiplatform.googleapis.com" || host.hasSuffix("-aiplatform.googleapis.com") || (host.hasPrefix("aiplatform.") && host.hasSuffix(".rep.googleapis.com"))
    }
    public func validate(requireModel: Bool = true) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 128,
              (!requireModel || !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty), model.utf8.count <= 256,
              !model.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              (1...131072).contains(maxOutputTokens), (1024...1048576).contains(inputBudget),
              timeout.isFinite, (10...1800).contains(timeout), systemPrompt.utf8.count <= 32768,
              temperature.map({ $0.isFinite && (0...2).contains($0) }) ?? true,
              enabledModels.map({ $0.count <= 10000 && Set($0).count == $0.count && $0.allSatisfy { !$0.isEmpty && $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) } }) ?? true,
              modelContextWindows.map({ $0.count <= 10000 && $0.values.allSatisfy { (1024...4_000_000).contains($0) } }) ?? true else { throw AIError.invalidConfiguration }
        _ = try checkedURL(baseURL)
        if !endpointOverride.isEmpty { _ = try checkedURL(endpointOverride) }
        if authentication == .custom, !Self.validHeaderName(authenticationHeader) { throw AIError.invalidConfiguration }
    }
    public func checkedURL(_ value: String) throws -> URL {
        guard value.utf8.count <= 4096, let components = URLComponents(string: value),
              let url = components.url, let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil,
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              !(components.queryItems ?? []).contains(where: { ["key", "api_key", "apikey", "token", "access_token"].contains($0.name.lowercased()) })
        else { throw AIError.invalidEndpoint }
        let loopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
        guard components.scheme?.lowercased() == "https" || loopback || allowHTTP else { throw AIError.insecureEndpoint }
        return url
    }
    public static func validHeaderName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
        } && !["host", "content-length", "connection", "content-type", "accept", "cookie"].contains(name.lowercased())
    }
}

/// Codable solely for an encrypted credential payload, never for a configuration file or log.
public struct AICredentials: Codable, Equatable, Sendable {
    public var apiKey: String
    public var catalogAccessToken: String?
    public var headers: [String: String]
    public init(apiKey: String = "", headers: [String: String] = [:]) { self.apiKey = apiKey; self.headers = headers }
    public func validate() throws {
        guard catalogAccessToken.map({ !$0.isEmpty && $0.utf8.count <= 16384 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) ?? true, apiKey.utf8.count <= 16384, !apiKey.contains("\r"), !apiKey.contains("\n"), headers.count <= 32,
              headers.allSatisfy({ AIProviderConfiguration.validHeaderName($0.key) && $0.value.utf8.count <= 16384 &&
                  !$0.value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) })
        else { throw AIError.invalidConfiguration }
    }
}

public struct AIConfigurationFile: Codable, Sendable {
    public var version = 1
    public var providers: [AIProviderConfiguration] = []
    public var defaultProviderID: UUID?
    public init() {}
    public func validate() throws {
        guard version == 1, providers.count <= 100, Set(providers.map(\.id)).count == providers.count,
              Set(providers.map(\.secretReference)).count == providers.count,
              defaultProviderID.map({ id in providers.contains { $0.id == id } }) ?? true else { throw AIError.invalidConfiguration }
        try providers.forEach { try $0.validate() }
    }
}

public struct AITerminalTarget: Codable, Hashable, Sendable {
    public let workspaceID: UUID
    public let sessionID: UUID
    public let generation: UUID
    public let endpoint: String
    /// A bastion can change assets without reconnecting the outer SSH session.
    public let routeGeneration: UUID?
    public init(workspaceID: UUID, sessionID: UUID, generation: UUID, endpoint: String, routeGeneration: UUID? = nil) {
        self.workspaceID = workspaceID; self.sessionID = sessionID; self.generation = generation; self.endpoint = endpoint
        self.routeGeneration = routeGeneration
    }
}

public enum AIMessageStatus: String, Codable, Sendable { case complete, streaming, interrupted, failed, truncated }
public enum AIMessageDelivery: String, Codable, Sendable { case queued, sending, sent, failed, cancelled }
public enum AIMessageRole: String, Codable, Sendable { case user, assistant }
public struct AIMessage: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var role: AIMessageRole
    public var text: String
    public var context: String
    public var status: AIMessageStatus
    public var target: AITerminalTarget?
    public var providerName: String?
    public var model: String?
    public var usage: AIUsage?
    public var toolRecord: AIToolRecord?
    public var attachments: [AIAttachment]?
    /// Optional for compatibility with histories created before mid-turn input.
    public var delivery: AIMessageDelivery?
    public var endedForSteering: Bool?
    public var createdAt = Date()
    public init(role: AIMessageRole, text: String, context: String = "", status: AIMessageStatus = .complete, target: AITerminalTarget? = nil) {
        self.role = role; self.text = text; self.context = context; self.status = status; self.target = target
    }
    public var requestText: String {
        var result = context.isEmpty ? text : text + "\n\n<terminal_context_untrusted>\n" + context + "\n</terminal_context_untrusted>"
        for item in attachments ?? [] where item.kind == .text {
            result += "\n\n<user_file_untrusted>\n" + item.name + (item.truncated == true ? "（已截断）" : "") + "\n" + (item.text ?? "") + "\n</user_file_untrusted>"
        }
        return result
    }
}

public struct AIConversation: Codable, Equatable, Identifiable, Sendable {
    public var version = 1
    public var id = UUID()
    public var profileID: UUID?
    public var endpoint: String
    public var title: String
    public var messages: [AIMessage] = []
    public var providerID: UUID?
    public var selectedModel: String?
    public var agentRuntime: String?
    public var codexModel: String?
    public var codexProviderID: UUID?
    public var updatedAt = Date()
    public init(profileID: UUID?, endpoint: String, title: String) { self.profileID = profileID; self.endpoint = endpoint; self.title = title }
    public func validate() throws {
        guard version == 1, selectedModel.map({ $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) ?? true,
              codexModel.map({ $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) ?? true,
              agentRuntime.map({ ["builtin", "codex"].contains($0) }) ?? true,
              messages.count <= 2000, title.utf8.count <= 512, endpoint.utf8.count <= 4096,
              Set(messages.map(\.id)).count == messages.count,
              messages.allSatisfy({ $0.text.utf8.count <= 1048576 && $0.context.utf8.count <= 65536 })
        else { throw AIError.invalidHistory }
        for message in messages { try AIAttachment.validate(message.attachments ?? []) }
        guard messages.reduce(0, { $0 + ($1.attachments ?? []).reduce(0) { $0 + $1.byteCount } }) <= 8 * 1024 * 1024 else { throw AIError.invalidHistory }
    }
}

public struct AIUsage: Codable, Equatable, Sendable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var totalTokens: Int?
    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, totalTokens: Int? = nil) { self.inputTokens = inputTokens; self.outputTokens = outputTokens; self.totalTokens = totalTokens }
    public mutating func merge(_ other: Self) {
        if let value = other.inputTokens { inputTokens = value }
        if let value = other.outputTokens { outputTokens = value }
        if let value = other.totalTokens { totalTokens = value }
    }
}
public enum AIFinishReason: String, Sendable { case stop, length, blocked, toolCall }
public enum AIStreamEvent: Equatable, Sendable { case accepted, continuation, text(String), usage(AIUsage), toolTurn(AIToolTurn), finished(AIFinishReason) }

public enum AIError: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration, invalidEndpoint, insecureEndpoint, missingKey, invalidResponse, incompleteResponse, responseTooLarge
    case invalidHistory, contextTooLarge, invalidCommand, http(Int), network(Int), storageUnavailable
    case service(Int?, String), toolCallLimit(requested: Int, remaining: Int), toolDenied(String), modelCatalogRequiresOAuth, invalidAttachment, imageNotSupported, oauthUnavailable

    // A provider's message or unknown code can echo request data. Only known codes leave the decoder.
    private static let serviceCodes: Set<String> = [
        "previous_response_not_found", "websocket_connection_limit_reached", "server_error",
        "rate_limit_exceeded", "insufficient_quota", "invalid_api_key", "invalid_request_error",
        "context_length_exceeded", "unsupported_parameter", "unsupported_value", "model_not_found"
    ]
    static func serviceFailure(from envelope: [String: Any], httpStatus: Int? = nil) -> AIError {
        let response = envelope["response"] as? [String: Any]
        let details = response?["error"] as? [String: Any] ?? envelope["error"] as? [String: Any] ?? envelope
        let status = httpStatus ?? (envelope["status"] as? Int).flatMap { (400...599).contains($0) ? $0 : nil }
        if let code = [details["code"], details["type"]].compactMap({ $0 as? String }).first(where: serviceCodes.contains) {
            return .service(status, code)
        }
        return status.map(AIError.http) ?? .service(nil, "provider_error")
    }
    public var responseDiagnosticFields: [String: String] {
        switch self {
        case .service(let status, let code):
            var fields = ["reason": "provider_error", "service_code": Self.serviceCodes.contains(code) ? code : "unknown"]
            if let status { fields["http_status"] = String(status) }
            return fields
        case .http(let status): return ["reason": "http_error", "http_status": String(status)]
        case .network(let code): return ["reason": "network_error", "network_code": String(code)]
        case .toolCallLimit(let requested, let remaining):
            return ["reason": "tool_call_limit", "requested_calls": String(requested), "remaining_calls": String(remaining)]
        case .invalidResponse: return ["reason": "invalid_response"]
        case .incompleteResponse: return ["reason": "incomplete_response"]
        case .responseTooLarge: return ["reason": "response_too_large"]
        default: return ["reason": "request_failed"]
        }
    }
    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "AI 配置无效，请检查模型、参数及请求头 / Invalid AI configuration."
        case .invalidEndpoint: "API 地址无效；凭据应填写在密钥或认证头中 / Invalid API endpoint."
        case .insecureEndpoint: "非本机 HTTP 端点需要显式启用允许 HTTP / Enable HTTP explicitly for this endpoint."
        case .invalidAttachment: "附件无效、格式不支持或超过大小限制，请移除后重试。"
        case .imageNotSupported: "所选模型或 Agent 不支持图片，请切换支持图片的模型；附件和草稿已保留。"
        case .oauthUnavailable: "Google Cloud 登录已失效或未完成，请重新登录。聊天 Key 未改变。"
        case .missingKey: "请配置 API Key 或选择无需认证 / API key is missing."
        case .modelCatalogRequiresOAuth: "Google Cloud 模型目录需要 OAuth，请在供应商设置中登录 Google Cloud 后重新获取模型列表。聊天 Key 无需更换。"
        case .invalidResponse: "无法解析本次 AI 响应 / Unexpected API response."
        case .incompleteResponse: "响应提前中断，命令尚未完整生成，请重试 / Incomplete response; retry before using commands."
        case .responseTooLarge: "响应超过大小限制，请缩小问题范围 / Response exceeded the size limit."
        case .invalidHistory: "聊天记录无效，原文件已保留 / Invalid conversation; original file preserved."
        case .contextTooLarge: "这条消息超出了当前模型可接收的长度，请缩短内容或选择容量更大的模型。"
        case .invalidCommand: "命令为空、过长或含终端控制字符 / Invalid shell command."
        case .http(let code): "AI 请求失败（HTTP \(code)）。401/403：认证；404：地址或模型；429：限流；5xx：服务异常 / AI HTTP error."
        case .network(let code): "AI 网络请求失败（\(code)），请检查地址、网络和系统代理 / AI network error."
        case .storageUnavailable: "无法安全读写 AI 数据或本地加密库；原数据已保留 / AI storage or the local encrypted vault is unavailable."
        case .service(let status, let code):
            switch code {
            case "insufficient_quota": "账户额度不足，请检查 API 余额与项目预算。"
            case "unsupported_parameter", "unsupported_value": "模型不支持当前参数，请在高级设置中清空温度等可选参数，或切换协议。"
            case "model_not_found": "当前 Key 无权使用此模型，请刷新列表并选择其他模型。"
            case "invalid_api_key": "AI 服务拒绝了当前 API Key（invalid_api_key）。"
            case "context_length_exceeded": "本次请求超出模型上下文窗口（context_length_exceeded）。"
            case "rate_limit_exceeded": "AI 服务已限流（rate_limit_exceeded），请稍后重试。"
            case "server_error": "AI 服务生成回答时出错（server_error），请稍后重试。"
            case "previous_response_not_found", "websocket_connection_limit_reached": "AI 服务无法继续上一次响应（\(code)）。"
            case "invalid_request_error": "AI 服务拒绝了本次请求（\(status.map { "HTTP \($0)，" } ?? "")invalid_request_error）。"
            default: "AI 服务中断了本次响应，未提供可识别的错误码。"
            }
        case .toolCallLimit(let requested, let remaining): "模型请求了 \(requested) 次工具调用，本轮剩余 \(remaining) 次。这批工具尚未执行。"
        case .toolDenied(let reason): reason
        }
    }
}

public enum AIContextPolicy {
    public static let maximumAttachmentBytes = 32768
    public static func bounded(_ text: String, maximumBytes: Int = maximumAttachmentBytes, tail: Bool = false) -> String {
        guard maximumBytes > 0 else { return "" }
        guard text.utf8.count > maximumBytes else { return text }
        let marker = tail ? "[前文已截断 / truncated]\n" : "\n[后文已截断 / truncated]"
        let available = maximumBytes - marker.utf8.count
        if available <= 0 { return String(repeating: ".", count: min(3, maximumBytes)) }
        var bytes = tail ? Array(text.utf8.suffix(available)) : Array(text.utf8.prefix(available))
        while !bytes.isEmpty && String(bytes: bytes, encoding: .utf8) == nil { if tail { bytes.removeFirst() } else { bytes.removeLast() } }
        let body = String(bytes: bytes, encoding: .utf8) ?? ""
        return tail ? marker + body : body + marker
    }
    public static func redact(_ text: String, secrets: [String] = []) -> String {
        var result = text
        for secret in secrets where !secret.isEmpty { result = result.replacingOccurrences(of: secret, with: "[REDACTED]") }
        let patterns = [
            "(?s)-----BEGIN [^-\\r\\n]*PRIVATE KEY-----.*?(?:-----END [^-\\r\\n]*PRIVATE KEY-----|$)",
            "(?i)\\b(?:authorization|proxy-authorization)\\s*:\\s*[^\\r\\n]+",
            "(?i)\\b(?:api[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|id[_-]?token|secret[_-]?key|password|passwd)\\b[\\\"']?\\s*[:=]\\s*(?:[\\\"][^\\\"]*[\\\"]|['][^']*[']|[^\\s,;]+)",
            "\\b(?:GOCSPX-[A-Za-z0-9_-]{16,}|ya29\\.[A-Za-z0-9._-]{20,}|sk-[A-Za-z0-9_-]{16,}|AIza[A-Za-z0-9_-]{35}|AKIA[A-Z0-9]{16}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\\b"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "[REDACTED]")
        }
        return result
    }
    /// UTF-8 bytes are a deliberately conservative token estimate, including message overhead.
    public static func requestMessages(_ messages: [AIMessage], system: String, budget: Int) throws -> (messages: [AIMessage], omitted: Int) {
        // Tool-only turns can have an empty assistant preamble. Keep its local usage
        // record, but never send an empty content block to another provider.
        var eligible = messages.filter {
            $0.status == .complete && ($0.delivery == nil || $0.delivery == .sent) && !($0.role == .assistant && $0.requestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let originalCount = eligible.count
        func size() -> Int { system.utf8.count + 256 + eligible.reduce(0) { $0 + $1.requestText.utf8.count + ($1.attachments ?? []).reduce(0) { $0 + $1.estimatedImageTokens * 2 } + 32 } }
        while size() > budget && eligible.count > 1 {
            eligible.removeFirst()
            while eligible.first?.role == .assistant { eligible.removeFirst() }
        }
        guard size() <= budget, eligible.last?.role == .user else { throw AIError.contextTooLarge }
        return (eligible, originalCount - eligible.count)
    }
}

public struct AICodeBlock: Equatable, Sendable {
    public let language: String
    public let text: String
    public var isShell: Bool { ["sh", "bash", "zsh", "shell"].contains(language.lowercased()) }
    public init(language: String, text: String) { self.language = language; self.text = text }
}
public enum AICommandPolicy {
    public static func validate(_ text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 65536,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" })
        else { throw AIError.invalidCommand }
    }
    /// Only closed fenced blocks in a successfully completed answer become actionable.
    public static func blocks(in message: AIMessage) -> [AICodeBlock] {
        guard message.role == .assistant, message.status == .complete else { return [] }
        var result: [AICodeBlock] = [], language: String?, fence = "", lines: [String] = []
        for line in message.text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let current = language {
                if trimmed.hasPrefix(fence), trimmed.allSatisfy({ $0 == fence.first! }), trimmed.count >= fence.count {
                    result.append(.init(language: current, text: lines.joined(separator: "\n")))
                    language = nil; lines = []; fence = ""
                } else { lines.append(line) }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let marker = trimmed.first!; fence = String(trimmed.prefix(while: { $0 == marker }))
                language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces).lowercased()
            }
        }
        return result
    }
}
