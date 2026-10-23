import Foundation

public struct CommandParameter: Codable, Equatable, Sendable {
    public var name: String
    public var raw = false
    public var sensitive = false
    public init(name: String, raw: Bool = false, sensitive: Bool = false) {
        self.name = name
        self.raw = raw
        self.sensitive = sensitive
    }
}
public enum CommandTemplate {
    public static func names(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{([a-zA-Z_][a-zA-Z0-9_]*)\}\}"#) else { return [] }
        var seen = Set<String>()
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            guard let range = Range($0.range(at: 1), in: text) else { return nil }
            let name = String(text[range])
            return seen.insert(name).inserted ? name : nil
        }
    }
    public static func render(_ text: String, parameters: [CommandParameter], values: [String: String]) throws -> String
    {
        let names = names(in: text)
        guard names.count <= 16 else { throw ConfigurationError("最多支持 16 个参数 / At most 16 parameters") }
        guard Set(parameters.map(\.name)).count == parameters.count else { throw ConfigurationError("重复的参数名称") }
        var result = text
        // Replace ranges once so parameter values containing {{...}} are never expanded again.
        let regex = try NSRegularExpression(pattern: #"\{\{([a-zA-Z_][a-zA-Z0-9_]*)\}\}"#)
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let nameRange = Range(match.range(at: 1), in: text), let range = Range(match.range, in: result) else {
                continue
            }
            let name = String(text[nameRange])
            guard names.contains(name), let value = values[name], !value.contains("\0") else {
                throw ConfigurationError("请填写参数：" + name)
            }
            let raw = parameters.first(where: { $0.name == name })?.raw == true
            if !raw {
                guard !text.contains("<<") else {
                    throw ConfigurationError("heredoc 请使用显式原文参数 / Use explicit raw parameters in heredocs")
                }
                guard let originalRange = Range(match.range, in: text) else {
                    throw ConfigurationError("Invalid placeholder")
                }
                var quote: Character?
                var escaped = false
                for character in text[..<originalRange.lowerBound] {
                    if escaped {
                        escaped = false
                        continue
                    }
                    if character == "\\" && quote != "'" {
                        escaped = true
                        continue
                    }
                    if let current = quote {
                        if character == current { quote = nil }
                    } else if character == "'" || character == "\"" || character == "`" {
                        quote = character
                    }
                }
                guard quote == nil, !escaped else {
                    throw ConfigurationError("普通参数占位符不能置于引号或转义符内 / Keep quoted parameters outside quotes and escapes")
                }
            }
            result.replaceSubrange(range, with: raw ? value : ShellArgument.quote(value))
        }
        guard result.utf8.count <= 65536 else { throw ConfigurationError("展开后的命令过长") }
        return result
    }
}
