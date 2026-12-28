import Foundation

public struct AIToolCall: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var arguments: String
    public init(id: String, name: String, arguments: String) { self.id = id; self.name = name; self.arguments = arguments }
    public func parameters() throws -> [String: String] {
        guard arguments.utf8.count <= 16384,
              let value = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: String] else { throw AIError.invalidCommand }
        return value
    }
}
public struct AIToolTurn: Equatable, Sendable {
    public var calls: [AIToolCall]
    /// Provider-native blocks, including signatures / encrypted reasoning. Never log these.
    public var payload: Data
    public init(calls: [AIToolCall], payload: Data) { self.calls = calls; self.payload = payload }
}
public struct AIToolResult: Equatable, Sendable {
    public var call: AIToolCall
    public var output: String
    public init(call: AIToolCall, output: String) { self.call = call; self.output = output }
}
public struct AIToolExchange: Equatable, Sendable {
    public var turn: AIToolTurn
    public var results: [AIToolResult]
    public init(turn: AIToolTurn, results: [AIToolResult]) { self.turn = turn; self.results = results }
}
public struct AIToolRecord: Codable, Equatable, Sendable {
    public var name: String
    public var command: String
    public var directory: String
    public var state: String
    public var output: String
    public var approvalDenied: Bool?
    public var isReadOnly: Bool?
    public var arguments: String?
    public var callID: String?
    public var actualTarget: String?
    public var executedCommand: String?
    public var exitCode: Int?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var outputTruncated: Bool?
    public var date = Date()
    public init(name: String, command: String, directory: String, state: String, output: String = "", approvalDenied: Bool? = nil) {
        self.name = name; self.command = command; self.directory = directory; self.state = state; self.output = output; self.approvalDenied = approvalDenied
    }
}
public struct AIToolDefinition: Sendable {
    public let name: String
    public let description: String
    public let parameters: [String: String]
    public init(_ name: String, _ description: String, parameters: [String: String] = [:]) {
        self.name = name; self.description = description; self.parameters = parameters
    }
    var schema: [String: Any] {
        ["type": "object", "properties": parameters.mapValues { ["type": "string", "description": $0] },
         "required": parameters.keys.sorted(), "additionalProperties": false]
    }
}

public enum AIToolWire {
    public static func apply(to body: inout [String: Any], kind: AIProtocolKind, tools: [AIToolDefinition], exchanges: [AIToolExchange]) throws {
        guard !tools.isEmpty else { return }
        let definitions = tools.map { ["name": $0.name, "description": $0.description, "parameters": $0.schema] }
        switch kind {
        case .openAIResponses:
            body["tools"] = definitions.map { $0.merging(["type": "function", "strict": true]) { a, _ in a } }
            body["include"] = ["reasoning.encrypted_content"]
        case .openAIChat, .ollama:
            body["tools"] = definitions.map { ["type": "function", "function": $0] }
        case .anthropic:
            body["tools"] = tools.map { ["name": $0.name, "description": $0.description, "input_schema": $0.schema] }
        case .gemini: body["tools"] = [["functionDeclarations": definitions]]
        }
        for exchange in exchanges {
            let payload = try JSONSerialization.jsonObject(with: exchange.turn.payload)
            let results = exchange.results
            switch kind {
            case .openAIResponses:
                guard let items = payload as? [[String: Any]] else { throw AIError.invalidResponse }
                body["input"] = (body["input"] as? [[String: Any]] ?? []) + items + results.map { ["type": "function_call_output", "call_id": $0.call.id, "output": $0.output] }
            case .openAIChat, .ollama:
                guard let message = payload as? [String: Any] else { throw AIError.invalidResponse }
                let outputs: [[String: Any]] = results.map {
                    kind == .ollama ? ["role": "tool", "tool_name": $0.call.name, "content": $0.output] : ["role": "tool", "tool_call_id": $0.call.id, "content": $0.output]
                }
                body["messages"] = (body["messages"] as? [[String: Any]] ?? []) + [message] + outputs
            case .anthropic:
                body["messages"] = (body["messages"] as? [[String: Any]] ?? []) + [
                    ["role": "assistant", "content": payload],
                    ["role": "user", "content": results.map { ["type": "tool_result", "tool_use_id": $0.call.id, "content": $0.output] }]]
            case .gemini:
                body["contents"] = (body["contents"] as? [[String: Any]] ?? []) + [
                    ["role": "model", "parts": payload],
                    ["role": "user", "parts": results.map {
                        var response: [String: Any] = ["name": $0.call.name, "response": ["output": $0.output]]
                        if !$0.call.id.hasPrefix("local_call_") { response["id"] = $0.call.id }
                        return ["functionResponse": response]
                    }]]
            }
        }
    }
}

/// Bounded by AIResponseDecoder. Accumulate raw protocol items only until a complete turn.
struct AIToolAccumulator: @unchecked Sendable {
    var kind: AIProtocolKind
    var items: [[String: Any]] = []
    var message: [String: Any] = ["role": "assistant", "content": ""]
    var calls: [Int: [String: Any]] = [:]
    var blocks: [Int: [String: Any]] = [:]
    var partialJSON: [Int: String] = [:]
    mutating func consume(_ value: [String: Any], streaming: Bool) {
        switch kind {
        case .openAIResponses:
            let response = value["response"] as? [String: Any] ?? value
            if let output = response["output"] as? [[String: Any]] { items = output }
        case .openAIChat:
            guard let choice = (value["choices"] as? [[String: Any]])?.first,
                  let delta = choice[streaming ? "delta" : "message"] as? [String: Any] else { return }
            if !streaming { message = delta; message["role"] = "assistant"; return }
            for key in ["content", "reasoning_content"] {
                if let text = delta[key] as? String { message[key] = (message[key] as? String ?? "") + text }
            }
            for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let index = call["index"] as? Int ?? 0
                var previous = calls[index] ?? ["type": "function"]
                if let id = call["id"] { previous["id"] = id }
                if let function = call["function"] as? [String: Any] {
                    var old = previous["function"] as? [String: Any] ?? [:]
                    for key in ["name", "arguments"] { if let part = function[key] as? String { old[key] = (old[key] as? String ?? "") + part } }
                    previous["function"] = old
                }
                calls[index] = previous
            }
        case .anthropic:
            if !streaming { items = value["content"] as? [[String: Any]] ?? []; return }
            let type = value["type"] as? String, index = value["index"] as? Int ?? 0
            if type == "content_block_start" { blocks[index] = value["content_block"] as? [String: Any] }
            if type == "content_block_delta", let delta = value["delta"] as? [String: Any] {
                if let json = delta["partial_json"] as? String { partialJSON[index, default: ""] += json }
                var block = blocks[index] ?? [:]
                for key in ["text", "thinking", "signature"] { if let text = delta[key] as? String { block[key] = (block[key] as? String ?? "") + text } }
                blocks[index] = block
            }
        case .gemini:
            if let candidate = (value["candidates"] as? [[String: Any]])?.first,
               let content = candidate["content"] as? [String: Any], let parts = content["parts"] as? [[String: Any]] { items += parts }
        case .ollama:
            guard let delta = value["message"] as? [String: Any] else { return }
            for key in ["content", "thinking"] { if let text = delta[key] as? String { message[key] = (message[key] as? String ?? "") + text } }
            if let list = delta["tool_calls"] as? [[String: Any]] { message["tool_calls"] = (message["tool_calls"] as? [[String: Any]] ?? []) + list }
        }
    }
    mutating func finish() throws -> AIToolTurn? {
        var result: [AIToolCall] = []
        func json(_ value: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self) }
        switch kind {
        case .openAIResponses:
            for item in items where item["type"] as? String == "function_call" {
                guard let id = item["call_id"] as? String, let name = item["name"] as? String, let args = item["arguments"] as? String else { throw AIError.invalidResponse }
                result.append(.init(id: id, name: name, arguments: args))
            }
        case .openAIChat, .ollama:
            if !calls.isEmpty { message["tool_calls"] = calls.sorted { $0.key < $1.key }.map(\.value) }
            for (index, item) in (message["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
                guard let function = item["function"] as? [String: Any], let name = function["name"] as? String else { throw AIError.invalidResponse }
                let args = try (function["arguments"] as? String) ?? json(function["arguments"] ?? [:])
                result.append(.init(id: item["id"] as? String ?? "call_\(index)", name: name, arguments: args))
            }
        case .anthropic:
            for (index, text) in partialJSON { blocks[index]?["input"] = try JSONSerialization.jsonObject(with: Data(text.utf8)) }
            if !blocks.isEmpty { items = blocks.sorted { $0.key < $1.key }.map(\.value) }
            for item in items where item["type"] as? String == "tool_use" {
                guard let id = item["id"] as? String, let name = item["name"] as? String else { throw AIError.invalidResponse }
                result.append(.init(id: id, name: name, arguments: try json(item["input"] ?? [:])))
            }
        case .gemini:
            for (index, item) in items.enumerated() {
                guard let call = item["functionCall"] as? [String: Any], let name = call["name"] as? String else { continue }
                let id = call["id"] as? String ?? "local_call_\(index)"
                result.append(.init(id: id, name: name, arguments: try json(call["args"] ?? [:])))
            }
        }
        guard !result.isEmpty else { return nil }
        guard Set(result.map(\.id)).count == result.count,
              result.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 256 && !$0.name.isEmpty && $0.name.utf8.count <= 128 && $0.arguments.utf8.count <= 16384 }) else { throw AIError.invalidResponse }
        guard result.count <= AIToolPolicy.maximumCalls else {
            throw AIError.toolCallLimit(requested: result.count, remaining: AIToolPolicy.maximumCalls)
        }
        let payload: Any = kind == .openAIChat || kind == .ollama ? message : items
        return .init(calls: result, payload: try JSONSerialization.data(withJSONObject: payload))
    }
}
