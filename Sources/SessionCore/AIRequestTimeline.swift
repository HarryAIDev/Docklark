import Foundation

/// Tool calls and their receipts form one indivisible entry. User updates may
/// follow an exchange, but must never be moved ahead of its provider-native data.
public enum AIRequestEntry: Sendable {
    case message(AIMessage)
    case exchange(AIToolExchange)
}

public struct AIRequestTimeline: Sendable {
    public var entries: [AIRequestEntry]
    public init(messages: [AIMessage]) { entries = messages.map(AIRequestEntry.message) }
    public mutating func append(_ message: AIMessage) {
        if let index = entries.firstIndex(where: { if case .message(let value) = $0 { value.id == message.id } else { false } }) {
            entries[index] = .message(message)
        } else { entries.append(.message(message)) }
    }
    public mutating func append(_ exchange: AIToolExchange) { entries.append(.exchange(exchange)) }
    public mutating func fit(system: String, budget: Int) throws {
        // Bound result text first. Signatures and encrypted reasoning stay intact.
        let exchanges = entries.compactMap { if case .exchange(let value) = $0 { value } else { nil } }
        var fitted = AIContextCapacity.fitExchanges(exchanges, byteBudget: budget / 2).makeIterator()
        entries = entries.map { if case .exchange = $0 { .exchange(fitted.next()!) } else { $0 } }
        func cost(_ entry: AIRequestEntry) -> Int {
            switch entry {
            case .message(let value): value.requestText.utf8.count + (value.attachments ?? []).reduce(0) { $0 + $1.estimatedImageTokens * 2 } + 32
            case .exchange(let value): AIContextCapacity.contextCost(value)
            }
        }
        var bytes = system.utf8.count + 256 + entries.reduce(0) { $0 + cost($1) }
        // Keep the current request, its tools, and every in-flight user update.
        // Only completed older user rounds can be removed as whole groups.
        while bytes > budget, let next = entries.indices.dropFirst().first(where: {
            if case .message(let value) = entries[$0] { return value.role == .user && value.delivery == nil }
            return false
        }) {
            bytes -= entries[..<next].reduce(0) { $0 + cost($1) }; entries.removeFirst(next)
        }
        guard bytes <= budget else { throw AIError.contextTooLarge }
    }
}
