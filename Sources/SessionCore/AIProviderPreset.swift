import Foundation

public struct AIProviderPreset: Sendable {
    public let id: String
    public let title: String
    public let kind: AIProtocolKind
    public let baseURL: String
    public static let all: [Self] = [
        .init(id: "openai", title: "OpenAI", kind: .openAIResponses, baseURL: "https://api.openai.com/v1"),
        .init(id: "anthropic", title: "Anthropic", kind: .anthropic, baseURL: "https://api.anthropic.com/v1"),
        .init(id: "gemini", title: "Google Gemini", kind: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta"),
        .init(id: "ollama", title: "Ollama", kind: .ollama, baseURL: "http://localhost:11434"),
        .init(id: "openrouter", title: "OpenRouter", kind: .openAIChat, baseURL: "https://openrouter.ai/api/v1"),
        .init(id: "qwen", title: "通义千问 Qwen", kind: .openAIChat, baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        .init(id: "deepseek", title: "DeepSeek", kind: .openAIChat, baseURL: "https://api.deepseek.com/v1"),
        .init(id: "kimi", title: "Kimi", kind: .openAIChat, baseURL: "https://api.moonshot.cn/v1"),
        .init(id: "zhipu", title: "智谱 GLM", kind: .openAIChat, baseURL: "https://open.bigmodel.cn/api/paas/v4"),
        .init(id: "doubao", title: "豆包 Doubao", kind: .openAIChat, baseURL: "https://ark.cn-beijing.volces.com/api/v3"),
        .init(id: "xiaomimimo", title: "Xiaomi MiMo", kind: .openAIChat, baseURL: "https://api.xiaomimimo.com/v1"),
        .init(id: "custom", title: "自定义兼容服务", kind: .openAIResponses, baseURL: "https://api.openai.com/v1")
    ]
    public static func inferred(_ provider: AIProviderConfiguration) -> Self {
        if let id = provider.brandID, let value = all.first(where: { $0.id == id }) { return value }
        let host = URL(string: provider.baseURL)?.host
        return all.first { $0.id != "custom" && ($0.id != "ollama" || provider.kind == .ollama) && URL(string: $0.baseURL)?.host == host } ?? all.last!
    }
    public static func iconData(_ id: String, dark: Bool) -> Data? {
        guard id.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }), let url = Bundle.module.url(forResource: id + (dark ? "-dark" : "-light"), withExtension: "png") else { return nil }
        return try? Data(contentsOf: url)
    }
}
