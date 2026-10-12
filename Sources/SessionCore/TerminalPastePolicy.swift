import Foundation

/// Clipboard text is user-selected but may contain unexpected pasted control sequences.
public enum TerminalPastePolicy {
    public static func needsConfirmation(_ text: String) throws -> Bool {
        guard text.utf8.count <= 65536 else { throw ConfigurationError("粘贴内容超过 64 KiB，请改用文件上传。") }
        guard !text.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\r" && $0 != "\t"
        }) else { throw ConfigurationError("粘贴内容包含 ESC、NUL 或其他隐藏控制字符，已阻止发送。") }
        return text.contains("\n") || text.contains("\r")
    }
}
