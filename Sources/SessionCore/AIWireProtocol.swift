import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum AIWireProtocol {
    public static func endpoint(_ provider: AIProviderConfiguration, models: Bool = false) throws -> URL {
        if !models, !provider.endpointOverride.isEmpty { return try provider.checkedURL(provider.endpointOverride) }
        var components = URLComponents(url: try provider.checkedURL(provider.baseURL), resolvingAgainstBaseURL: false)!
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        // Accept a pasted full endpoint without duplicating its suffix.
        for suffix in ["/chat/completions", "/responses", "/messages", "/chat", "/tags", "/models"] where path.hasSuffix(suffix) {
            path.removeLast(suffix.count); break
        }
        if provider.kind == .gemini, let range = path.range(of: "/models/") { path = String(path[..<range.lowerBound]) }
        if models, provider.isGoogleCloudGemini {
            // Model Garden's catalog is publisher-scoped, unlike generation's
            // project/location resource. The catalog requires OAuth even when
            // generation accepts a Cloud authorization key.
            let version = path.split(separator: "/").first.map(String.init) ?? "v1beta1"
            path = "/" + version + "/publishers/google"
        }
        let suffix: String
        if models { suffix = provider.kind == .ollama ? "/tags" : "/models" }
        else {
            switch provider.kind {
            case .openAIChat: suffix = "/chat/completions"
            case .openAIResponses: suffix = "/responses"
            case .anthropic: suffix = "/messages"
            case .ollama: suffix = "/chat"
            case .gemini:
                let name = provider.model.hasPrefix("models/") ? String(provider.model.dropFirst(7)) : provider.model
                let safe = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_."))) ?? ""
                suffix = "/models/" + safe + (provider.streaming ? ":streamGenerateContent" : ":generateContent")
            }
        }
        components.percentEncodedPath = path + suffix
        if provider.kind == .gemini {
            var items = components.queryItems ?? []; items.removeAll { $0.name == "alt" }
            if models, provider.isGoogleCloudGemini { items.removeAll { $0.name == "pageSize" }; items.append(.init(name: "pageSize", value: "100")) }
            if provider.streaming && !models { items.append(.init(name: "alt", value: "sse")) }
            components.queryItems = items.isEmpty ? nil : items
        }
        guard let url = components.url else { throw AIError.invalidEndpoint }; return url
    }

    public static func request(provider: AIProviderConfiguration, credentials: AICredentials, messages: [AIMessage], system: String,
                               models: Bool = false, tools: [AIToolDefinition] = [], exchanges: [AIToolExchange] = [], timeline: [AIRequestEntry]? = nil) throws -> URLRequest {
        try provider.validate(requireModel: !models); try credentials.validate()
        var request = URLRequest(url: try endpoint(provider, models: models), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: provider.timeout)
        request.httpMethod = models ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(models || !provider.streaming ? "application/json" : provider.kind == .ollama ? "application/x-ndjson" : "text/event-stream", forHTTPHeaderField: "Accept")
        let catalogOAuth = models && provider.isGoogleCloudGemini ? credentials.catalogAccessToken : nil
        let auth: AIAuthentication = catalogOAuth != nil ? .bearer : provider.authentication == .automatic ? {
            switch provider.kind { case .anthropic: .apiKey; case .gemini: .googleKey; case .ollama: .none; default: .bearer }
        }() : provider.authentication
        let header: String?
        switch auth {
        case .automatic, .none: header = nil
        case .bearer: header = "Authorization"
        case .apiKey: header = "x-api-key"
        case .googleKey: header = "x-goog-api-key"
        case .custom: header = provider.authenticationHeader
        }
        if let header {
            let value = catalogOAuth ?? credentials.apiKey
            guard !value.isEmpty else { throw AIError.missingKey }
            request.setValue((auth == .bearer ? "Bearer " : "") + value, forHTTPHeaderField: header)
        }
        if provider.kind == .anthropic { request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version") }
        for (name, value) in credentials.headers where catalogOAuth == nil || !["authorization", "x-goog-api-key", "x-api-key"].contains(name.lowercased()) { request.setValue(value, forHTTPHeaderField: name) }
        if models { return request }
        try messages.forEach { try AIAttachment.validate($0.attachments ?? []) }
        if messages.contains(where: { ($0.attachments ?? []).contains { $0.kind == .image } }), AIModelDescriptor(id: provider.model).imageSupport == false { throw AIError.imageNotSupported }
        var body = messageBody(provider: provider, messages: messages, system: system, host: request.url?.host?.lowercased())
        if let timeline {
            let key = provider.kind == .gemini ? "contents" : provider.kind == .openAIResponses ? "input" : "messages"
            body[key] = provider.kind == .openAIChat || provider.kind == .ollama ? [["role": "system", "content": system]] : []
            for entry in timeline {
                switch entry {
                case .message(let message):
                    try AIAttachment.validate(message.attachments ?? [])
                    if (message.attachments ?? []).contains(where: { $0.kind == .image }), AIModelDescriptor(id: provider.model).imageSupport == false { throw AIError.imageNotSupported }
                    var items = messageBody(provider: provider, messages: [message], system: system, host: request.url?.host?.lowercased())[key] as? [[String: Any]] ?? []
                    if provider.kind == .openAIChat || provider.kind == .ollama { items.removeFirst() }
                    body[key] = (body[key] as? [[String: Any]] ?? []) + items
                case .exchange(let exchange):
                    try AIToolWire.apply(to: &body, kind: provider.kind, tools: tools, exchanges: [exchange])
                }
            }
        }
        if let temperature = provider.temperature {
            if provider.kind == .gemini {
                var config = body["generationConfig"] as! [String: Any]; config["temperature"] = temperature; body["generationConfig"] = config
            } else if provider.kind == .ollama {
                var options = body["options"] as! [String: Any]; options["temperature"] = temperature; body["options"] = options
            } else { body["temperature"] = temperature }
        }
        try AIToolWire.apply(to: &body, kind: provider.kind, tools: tools, exchanges: exchanges)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private static func messageBody(provider: AIProviderConfiguration, messages: [AIMessage], system: String, host: String?) -> [String: Any] {
        let turns: [[String: Any]] = messages.map { message in
            let images = (message.attachments ?? []).filter { $0.kind == .image }
            if images.isEmpty { return ["role": message.role.rawValue, "content": message.requestText] }
            let blocks: [[String: Any]] = [["type": "text", "text": message.requestText]] + images.map {
                ["type": "image_url", "image_url": ["url": "data:" + $0.mimeType! + ";base64," + $0.data!.base64EncodedString()]]
            }
            return ["role": message.role.rawValue, "content": blocks]
        }
        var body: [String: Any] = ["model": provider.model, "stream": provider.streaming]
        switch provider.kind {
        case .openAIChat:
            body["messages"] = [["role": "system", "content": system]] + turns
            // Official OpenAI accepts max_completion_tokens, including modern reasoning models
            // which reject the legacy max_tokens default. Keep explicit gateway compatibility.
            let kimiK3 = ["api.moonshot.cn", "api.moonshot.ai"].contains(host ?? "") && provider.model.hasPrefix("kimi-k3")
            let tokenField: AIChatTokenField = host == "api.openai.com" || kimiK3 ? .maxCompletionTokens : provider.chatTokenField
            body[tokenField.rawValue] = provider.maxOutputTokens
            // Optional usage flags are intentionally omitted: many compatible gateways reject them.
        case .openAIResponses:
            body["input"] = messages.map { message -> [String: Any] in
                let images = (message.attachments ?? []).filter { $0.kind == .image }
                if images.isEmpty { return ["role": message.role.rawValue, "content": message.requestText] }
                return ["role": message.role.rawValue, "content": [["type": "input_text", "text": message.requestText]] + images.map {
                    ["type": "input_image", "image_url": "data:" + $0.mimeType! + ";base64," + $0.data!.base64EncodedString()]
                }]
            }; body["instructions"] = system
            body["max_output_tokens"] = provider.maxOutputTokens; body["store"] = false
        case .anthropic:
            body["messages"] = messages.map { message -> [String: Any] in
                let images = (message.attachments ?? []).filter { $0.kind == .image }
                if images.isEmpty { return ["role": message.role.rawValue, "content": message.requestText] }
                return ["role": message.role.rawValue, "content": [["type": "text", "text": message.requestText]] + images.map {
                    ["type": "image", "source": ["type": "base64", "media_type": $0.mimeType!, "data": $0.data!.base64EncodedString()]]
                }]
            }; body["system"] = system; body["max_tokens"] = provider.maxOutputTokens
        case .gemini:
            body = ["systemInstruction": ["parts": [["text": system]]],
                    "contents": messages.map { message in ["role": message.role == .assistant ? "model" : "user", "parts": [["text": message.requestText]] + (message.attachments ?? []).filter { $0.kind == .image }.map { ["inlineData": ["mimeType": $0.mimeType!, "data": $0.data!.base64EncodedString()]] }] },
                    "generationConfig": ["maxOutputTokens": provider.maxOutputTokens]]
        case .ollama:
            body["messages"] = [["role": "system", "content": system]] + messages.map { message -> [String: Any] in
                var value: [String: Any] = ["role": message.role.rawValue, "content": message.requestText]
                let images = (message.attachments ?? []).filter { $0.kind == .image }.compactMap { $0.data?.base64EncodedString() }
                if !images.isEmpty { value["images"] = images }; return value
            }
            body["options"] = ["num_predict": provider.maxOutputTokens]
        }
        return body
    }

    public static func models(from data: Data, kind: AIProtocolKind) throws -> [String] {
        try modelCatalog(from: data, kind: kind).map(\.id)
    }
    public static func modelCatalog(from data: Data, kind: AIProtocolKind) throws -> [AIModelDescriptor] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = (object[kind == .ollama || kind == .gemini ? "models" : "data"] ?? (kind == .gemini ? object["publisherModels"] : nil)) as? [[String: Any]] else { throw AIError.invalidResponse }
        var result: [String: AIModelDescriptor] = [:]
        for item in list.prefix(10000) {
            guard let value = (item["id"] ?? item["name"] ?? item["model"]) as? String, !value.isEmpty, value.utf8.count <= 256 else { continue }
            let name: String
            if kind == .gemini, let range = value.range(of: "models/", options: .backwards) { name = String(value[range.upperBound...]) }
            else { name = value }
            let keys = ["context_window", "context_length", "contextWindow", "inputTokenLimit", "max_context_length"]
            let capacity = keys.compactMap { item[$0] as? Int }.first { (1024...4_000_000).contains($0) }
            result[name] = AIModelDescriptor(id: name, contextWindow: capacity)
        }
        return result.values.sorted { $0.id < $1.id }
    }
}

/// Byte framing precedes UTF-8 decoding so a network chunk can split any character or SSE line.
public struct AIResponseDecoder: Sendable {
    private let kind: AIProtocolKind
    private let streaming: Bool
    private var pending = Data()
    private var eventData: [String] = []
    private var eventBytes = 0
    private var received = 0
    private var finishReason: AIFinishReason?
    private var hasText = false
    private var sawTerminalEvent = false
    private var tools: AIToolAccumulator?
    public init(kind: AIProtocolKind, streaming: Bool, captureTools: Bool = false) {
        self.kind = kind; self.streaming = streaming
        if captureTools { tools = AIToolAccumulator(kind: kind) }
    }
    public mutating func consume(_ data: Data) throws -> [AIStreamEvent] {
        received += data.count
        guard received <= 4 * 1024 * 1024 else { throw AIError.responseTooLarge }
        pending.append(data)
        guard streaming else { return [] }
        var events: [AIStreamEvent] = []
        while let newline = pending.firstIndex(of: 10) {
            var bytes = pending[..<newline]; if bytes.last == 13 { bytes = bytes.dropLast() }
            guard let line = String(data: bytes, encoding: .utf8) else { throw AIError.invalidResponse }
            pending.removeSubrange(...newline)
            events += try consumeLine(line)
        }
        guard pending.count <= 1024 * 1024 else { throw AIError.responseTooLarge }
        return events
    }
    public mutating func finish() throws -> [AIStreamEvent] {
        var events: [AIStreamEvent] = []
        if streaming {
            if !pending.isEmpty {
                guard let line = String(data: pending, encoding: .utf8) else { throw AIError.invalidResponse }
                events += try consumeLine(line.trimmingCharacters(in: .newlines)); pending = Data()
            }
            events += try flushEvent()
        } else { events += try decode(pending); pending = Data() }
        guard var reason = finishReason else { throw AIError.incompleteResponse }
        if reason == .stop || reason == .toolCall, let turn = try tools?.finish() {
            events.append(.toolTurn(turn)); reason = .toolCall
        }
        if streaming && (kind == .anthropic || kind == .openAIChat), !sawTerminalEvent { throw AIError.incompleteResponse }
        guard hasText || reason != .stop else { throw AIError.invalidResponse }
        events.append(.finished(reason)); return events
    }
    private mutating func consumeLine(_ line: String) throws -> [AIStreamEvent] {
        if kind == .ollama {
            return line.trimmingCharacters(in: .whitespaces).isEmpty ? [] : try decode(Data(line.utf8))
        }
        if line.isEmpty { return try flushEvent() }
        if line.hasPrefix("data:") {
            let value = line.dropFirst(5); let content = String(value.first == " " ? value.dropFirst() : value)
            eventBytes += content.utf8.count
            guard eventBytes <= 1024 * 1024 else { throw AIError.responseTooLarge }
            eventData.append(content)
        }
        return [] // event names, comments and future fields are safe to ignore.
    }
    private mutating func flushEvent() throws -> [AIStreamEvent] {
        guard !eventData.isEmpty else { return [] }
        let text = eventData.joined(separator: "\n"); eventData = []; eventBytes = 0
        if text == "[DONE]" { sawTerminalEvent = true; return [] }
        return try decode(Data(text.utf8))
    }
    private mutating func reason(_ value: String?) {
        guard let value else { return }
        switch value.lowercased() {
        case "stop", "end_turn", "stop_sequence", "completed": finishReason = .stop
        case "length", "max_tokens", "max_output_tokens": finishReason = .length
        case "tool_calls", "function_call", "tool_use": finishReason = .toolCall
        default: finishReason = .blocked
        }
    }
    private mutating func decode(_ data: Data) throws -> [AIStreamEvent] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AIError.invalidResponse }
        let type = value["type"] as? String
        if type == "error" || (value["error"] != nil && !(value["error"] is NSNull))
            || (kind == .openAIResponses && (type == "response.failed" || type == "response.error" || value["status"] as? String == "failed")) {
            throw AIError.serviceFailure(from: value)
        }
        tools?.consume(value, streaming: streaming)
        var result: [AIStreamEvent] = []
        func text(_ string: String?) { if let string, !string.isEmpty { result.append(.text(string)) } }
        func usage(_ item: [String: Any]?, input: String, output: String) {
            guard let item else { return }
            func tokens(_ value: Any?) -> Int? { (value as? Int).flatMap { (0...16_000_000).contains($0) ? $0 : nil } }
            var inputValue = tokens(item[input])
            if let count = inputValue, input == "input_tokens", kind == .anthropic {
                inputValue = count + (tokens(item["cache_read_input_tokens"]) ?? 0) + (tokens(item["cache_creation_input_tokens"]) ?? 0)
            }
            let outputValue = tokens(item[output])
            guard inputValue != nil || outputValue != nil else { return }
            let total = tokens(item["total_tokens"] ?? item["totalTokenCount"])
            result.append(.usage(.init(inputTokens: inputValue, outputTokens: outputValue, totalTokens: total.flatMap { $0 >= 0 ? $0 : nil })))
        }
        switch kind {
        case .openAIChat:
            for choice in (value["choices"] as? [[String: Any]] ?? []).prefix(1) {
                let delta = choice[streaming ? "delta" : "message"] as? [String: Any]
                text(delta?["content"] as? String)
                if delta?["tool_calls"] != nil { finishReason = .toolCall }
                reason(choice["finish_reason"] as? String)
            }
            usage(value["usage"] as? [String: Any], input: "prompt_tokens", output: "completion_tokens")
        case .openAIResponses:
            let type = value["type"] as? String ?? ""
            if type == "response.output_text.delta" { text(value["delta"] as? String) }
            let response = (value["response"] as? [String: Any]) ?? value
            if !streaming {
                for item in response["output"] as? [[String: Any]] ?? [] {
                    if item["type"] as? String == "function_call" { finishReason = .toolCall }
                    for block in item["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "output_text" { text(block["text"] as? String) }
                }
            }
            if type == "response.completed" || (!streaming && response["status"] as? String == "completed") {
                if finishReason != .toolCall { finishReason = .stop }
            }
            if type == "response.incomplete" || response["status"] as? String == "incomplete" {
                reason((response["incomplete_details"] as? [String: Any])?["reason"] as? String ?? "length")
            }
            if type == "response.output_item.added", let item = value["item"] as? [String: Any], item["type"] as? String == "function_call" { finishReason = .toolCall }
            usage(response["usage"] as? [String: Any], input: "input_tokens", output: "output_tokens")
        case .anthropic:
            let type = value["type"] as? String ?? ""
            if type == "message_stop" { sawTerminalEvent = true }
            if type == "content_block_delta", let delta = value["delta"] as? [String: Any], delta["type"] as? String == "text_delta" { text(delta["text"] as? String) }
            if !streaming { for block in value["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "text" { text(block["text"] as? String) } }
            let message = value["message"] as? [String: Any]
            let delta = value["delta"] as? [String: Any]
            reason((delta?["stop_reason"] ?? value["stop_reason"]) as? String)
            usage((message?["usage"] ?? value["usage"]) as? [String: Any], input: "input_tokens", output: "output_tokens")
        case .gemini:
            for candidate in (value["candidates"] as? [[String: Any]] ?? []).prefix(1) {
                let content = candidate["content"] as? [String: Any]
                for part in content?["parts"] as? [[String: Any]] ?? [] where part["thought"] as? Bool != true { text(part["text"] as? String) }
                reason(candidate["finishReason"] as? String)
            }
            if (value["promptFeedback"] as? [String: Any])?["blockReason"] != nil { finishReason = .blocked }
            usage(value["usageMetadata"] as? [String: Any], input: "promptTokenCount", output: "candidatesTokenCount")
        case .ollama:
            let message = value["message"] as? [String: Any]; text(message?["content"] as? String)
            if let calls = message?["tool_calls"] as? [Any], !calls.isEmpty { finishReason = .toolCall }
            if value["done"] as? Bool == true {
                if finishReason != .toolCall { reason(value["done_reason"] as? String ?? "stop") }
                usage(value, input: "prompt_eval_count", output: "eval_count")
            }
        }
        if result.contains(where: { if case .text = $0 { true } else { false } }) { hasText = true }
        return result
    }
}
