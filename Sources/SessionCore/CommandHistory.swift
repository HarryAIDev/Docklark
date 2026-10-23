import Foundation

public struct CommandHistoryEntry: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    public let targets: [String]
    public let dangerous: Bool
    public let date: Date
}

/// Ephemeral command-composer history. It deliberately has no serialization API.
public struct CommandHistory: Sendable {
    public private(set) var entries: [CommandHistoryEntry] = []
    public let limit: Int
    public let maximumBytes: Int
    public init(limit: Int = 500, maximumBytes: Int = 2 * 1024 * 1024) {
        self.limit = max(1, limit); self.maximumBytes = max(1, maximumBytes)
    }
    public mutating func record(_ text: String, targets: [String], dangerous: Bool = false,
                                allowed: Bool = true, at date: Date = Date()) {
        guard allowed, !text.hasPrefix(" "), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= min(65536, maximumBytes),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }) else { return }
        let targets = Array(Set(targets)).sorted()
        guard text.utf8.count + targets.reduce(0, { $0 + $1.utf8.count }) <= maximumBytes else { return }
        let old = entries.first { $0.text == text && $0.targets == targets }
        entries.removeAll { $0.text == text && $0.targets == targets }
        entries.insert(.init(id: old?.id ?? UUID(), text: text, targets: targets, dangerous: dangerous, date: date), at: 0)
        var bytes = entries.reduce(0) { $0 + $1.text.utf8.count + $1.targets.reduce(0) { $0 + $1.utf8.count } }
        while entries.count > limit || bytes > maximumBytes {
            let last = entries.removeLast(); bytes -= last.text.utf8.count + last.targets.reduce(0) { $0 + $1.utf8.count }
        }
    }
    public mutating func remove(_ id: UUID) { entries.removeAll { $0.id == id } }
    public mutating func clear() { entries.removeAll() }
    public func matching(_ query: String, preferredTarget: String? = nil) -> [CommandHistoryEntry] {
        entries.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) || $0.targets.contains { $0.localizedCaseInsensitiveContains(query) } }
            .sorted {
                let a = preferredTarget.map($0.targets.contains) ?? false, b = preferredTarget.map($1.targets.contains) ?? false
                return a != b ? a : $0.date > $1.date
            }
    }
}

public struct ShellPathCompletionContext: Equatable, Sendable {
    public let range: NSRange
    public let token: String
    /// Completion is intentionally limited to the token ending at the caret at the end of the draft.
    /// Quotes/escapes are decoded as data; shell expansions are never evaluated.
    public static func parse(_ text: String, selection: NSRange) -> Self? {
        guard selection.length == 0, selection.location == (text as NSString).length else { return nil }
        var offset = 0, start = 0, token = "", quote: Character?, escaped = false, doubleQuoteEscape = false, expansion = false
        for character in text {
            let length = String(character).utf16.count
            defer { offset += length }
            if escaped {
                if doubleQuoteEscape && !["$", "`", "\"", "\\", "\n"].contains(character) { token.append("\\") }
                token.append(character); escaped = false; continue
            }
            if character == "\\", quote != "'" { escaped = true; doubleQuoteEscape = quote == "\""; continue }
            if (character == "$" || character == "`"), quote != "'" { expansion = true }
            if let current = quote {
                if character == current { quote = nil } else { token.append(character) }
            } else if character == "'" || character == "\"" { quote = character }
            else if character.isWhitespace || ";|&".contains(character) {
                token = ""; expansion = false; start = offset + length
            } else { token.append(character) }
        }
        guard !escaped, !expansion, !token.hasPrefix("#"),
              !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return .init(range: NSRange(location: start, length: offset - start), token: token)
    }
    public static func directoryAndPrefix(_ token: String, base: SFTPRemotePath) throws -> (SFTPRemotePath, String) {
        guard !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !token.hasPrefix("~") || token == "~" || token.hasPrefix("~/") else {
            throw ConfigurationError("路径不支持 Shell 展开 / Shell expansions are not supported")
        }
        let home = token == "~" || token.hasPrefix("~/")
        let value = home ? (token == "~" ? "" : String(token.dropFirst(2))) : token
        let prefix = value.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let directory = String(value.dropLast(prefix.count))
        if directory.hasPrefix("/") { try SFTPPath.validate(directory); return (SFTPRemotePath(directory), prefix) }
        let root = home ? SFTPRemotePath(".") : base
        if directory.isEmpty { return (root, prefix) }
        guard let base = root.utf8 else { throw SFTPError.invalidPath }
        let path = base + (base.hasSuffix("/") ? "" : "/") + directory
        try SFTPPath.validate(path)
        return (SFTPRemotePath(path), prefix)
    }
    public static func replacement(directory: SFTPRemotePath, entry: SFTPEntry) -> String? {
        guard let name = entry.rawName.utf8, !name.isEmpty,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let path = try? directory.appending(entry.rawName), let value = path.utf8,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return ShellArgument.quote(value + (entry.attributes.kind == .directory ? "/" : ""))
    }
}
