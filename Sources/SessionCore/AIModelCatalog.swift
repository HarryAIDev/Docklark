import Foundation

public struct AIModelDescriptor: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var contextWindow: Int?
    public var isConversation: Bool {
        let name = id.lowercased()
        return !["embedding", "whisper", "tts", "transcribe", "image", "dall-e", "moderation", "realtime", "audio", "instruct"].contains(where: name.contains)
    }
    public var imageSupport: Bool? {
        let name = id.lowercased()
        if name == "deepseek-v4-pro" || name.hasPrefix("o1-mini") { return false }
        if ["gpt-6", "gpt-5", "gpt-4.1", "gpt-4o", "claude-", "gemini-", "kimi-k3", "llava"].contains(where: name.hasPrefix) || name == "deepseek-flash" { return true }
        return nil
    }
    public var toolSupport: Bool? {
        let name = id.lowercased()
        if !isConversation || ["o1-mini", "o1-preview"].contains(where: name.hasPrefix) { return false }
        if ["gpt-", "claude-", "gemini-", "qwen3", "llama3.1", "llama3.3"].contains(where: name.hasPrefix) { return true }
        if name.hasPrefix("kimi-k3") || ["deepseek-flash", "deepseek-v4-pro"].contains(name) { return true }
        return nil
    }
    public init(id: String, contextWindow: Int? = nil) { self.id = id; self.contextWindow = contextWindow }
    public static func conversations(_ ids: [String]) -> [Self] {
        Array(Set(ids)).sorted().map { Self(id: $0) }.filter(\.isConversation)
    }
}

public enum AIMessagePart: Equatable, Sendable {
    case text(String), code(AICodeBlock)
    public static func parse(_ text: String) -> [Self] {
        var result: [Self] = [], prose: [String] = [], code: [String] = []
        var fence: String?, language = "", opening = ""
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.hasPrefix(marker), trimmed.allSatisfy({ $0 == marker.first! }) {
                    result.append(.code(.init(language: language, text: code.joined(separator: "\n"))))
                    code = []; fence = nil
                } else { code.append(line) }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if !prose.isEmpty { result.append(.text(prose.joined(separator: "\n"))); prose = [] }
                opening = line; let marker = String(trimmed.prefix(while: { $0 == trimmed.first! }))
                fence = marker; language = String(trimmed.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            } else { prose.append(line) }
        }
        if fence != nil { prose += [opening] + code }
        if !prose.isEmpty {
            let text = prose.joined(separator: "\n")
            if case .text(let previous) = result.last { result.removeLast(); result.append(.text(previous + "\n" + text)) }
            else { result.append(.text(text)) }
        }
        return result
    }
}
