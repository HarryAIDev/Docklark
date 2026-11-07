import Foundation

/// Catalog values are model specifications, not the old provider-wide UTF-8 byte cap.
public enum AIContextCapacity {
    public static func knownWindow(_ model: String) -> Int? {
        let name = model.lowercased()
        if ["gpt-6-astra", "gpt-6.1-sol", "gpt-6.1-terra"].contains(where: name.hasPrefix) { return 1_050_000 }
        if name.hasPrefix("gpt-4.1") { return 1_047_576 }
        if name.hasPrefix("gpt-5-mini") { return 400_000 }
        if name.hasPrefix("gemini-2.5-flash") || name.hasPrefix("gemini-2.5-pro") { return 1_048_576 }
        if ["gemini-3.8-flash", "gemini-4-argon", "kimi-k3"].contains(where: name.hasPrefix) || ["deepseek-flash", "deepseek-v4-pro"].contains(name) { return 1_048_576 }
        if ["claude-fable-5", "claude-mythos-5", "claude-opus-5", "claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8", "claude-sonnet-5", "claude-sonnet-4-6", "claude-haiku-5"].contains(where: name.hasPrefix) { return 1_000_000 }
        if name.hasPrefix("claude-") { return 200_000 }
        return nil
    }
    public static func window(_ provider: AIProviderConfiguration) -> Int {
        provider.modelContextWindows?[provider.model] ?? knownWindow(provider.model) ?? (provider.kind == .ollama ? 8192 : 128_000)
    }
    public static func isEstimated(_ provider: AIProviderConfiguration) -> Bool {
        provider.modelContextWindows?[provider.model] == nil && knownWindow(provider.model) == nil
    }
    public static func label(_ tokens: Int) -> String {
        tokens >= 1_000_000 ? String(format: "%.2fM", Double(tokens) / 1_000_000) : String(format: "%.0fK", Double(tokens) / 1000)
    }
    public static func inputBytes(_ provider: AIProviderConfiguration) -> Int {
        // Conservative two-byte token estimate; reserve space for tool definitions
        // and the output, while allowing the selected model's actual long window.
        let tokens = window(provider)
        return min(8 * 1024 * 1024, max(2048, tokens - min(provider.maxOutputTokens, tokens / 4) - 4096) * 2)
    }
    public static func estimatedTokens(_ text: String) -> Int { (text.utf8.count + 1) / 2 }
    public static func contextCost(_ exchange: AIToolExchange) -> Int {
        // Signatures and encrypted reasoning must round-trip intact. Their byte
        // size is not a text-token count, and must not consume the old 16 KiB cap.
        func textBytes(_ value: Any) -> Int {
            if let value = value as? String { return value.utf8.count }
            if let values = value as? [Any] { return values.reduce(0) { $0 + textBytes($1) } }
            if let object = value as? [String: Any] {
                return object.reduce(0) { result, item in
                    ["encrypted_content", "signature", "thoughtSignature", "id"].contains(item.key) ? result : result + textBytes(item.value)
                }
            }
            return 0
        }
        return ((try? JSONSerialization.jsonObject(with: exchange.turn.payload)).map(textBytes) ?? exchange.turn.payload.count) + exchange.results.reduce(0) { $0 + $1.output.utf8.count + 64 }
    }
    public static func fitExchanges(_ original: [AIToolExchange], byteBudget: Int) -> [AIToolExchange] {
        var result = original
        var allowance = 32768
        while result.reduce(0, { $0 + contextCost($1) }) > byteBudget, allowance > 512 {
            allowance /= 2
            result = result.map { item in
                var copy = item
                copy.results = item.results.map { .init(call: $0.call, output: AIContextPolicy.bounded($0.output, maximumBytes: allowance)) }
                return copy
            }
        }
        return result
    }
}
