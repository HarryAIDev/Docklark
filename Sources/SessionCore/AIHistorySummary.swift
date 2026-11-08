import Foundation

/// Bounded, in-memory search metadata. The complete conversation remains encrypted.
public struct AIHistorySummary: Equatable, Identifiable, Sendable {
    public let conversation: AIConversation
    public let preview: String
    public let modelLabel: String
    private let searchable: String
    public var id: UUID { conversation.id }
    public init(_ source: AIConversation) {
        var metadata = source; metadata.messages = []; metadata.title = AIContextPolicy.redact(source.title); conversation = metadata
        modelLabel = source.messages.last(where: { $0.model != nil })?.model ?? source.codexModel ?? source.selectedModel ?? ""
        let recent = source.messages.suffix(12)
        let texts = recent.map { AIContextPolicy.bounded($0.text, maximumBytes: 1200) + "\n" + AIContextPolicy.bounded($0.toolRecord?.output ?? "", maximumBytes: 512) }
        let last = recent.last(where: { !$0.text.isEmpty && $0.toolRecord == nil })?.text ?? ""
        let readable = AIContextPolicy.redact(String(last.prefix(1024))).components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("~~~") }
            .joined(separator: " ").replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        preview = String(readable.prefix(160))
        searchable = AIContextPolicy.redact(([source.title, source.endpoint, modelLabel] + texts).joined(separator: "\n"))
    }
    public func matches(_ query: String) -> Bool {
        let words = String(query.prefix(512)).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.prefix(16)
        return words.allSatisfy { searchable.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
    public func belongs(to endpoint: String?, profileID: UUID?) -> Bool { conversation.endpoint == endpoint && conversation.profileID == profileID }
}
