import Foundation

/// Clipboard text is user-selected but may contain unexpected pasted control sequences.
public enum TerminalPastePolicy {
    public static func needsConfirmation(_ text: String) throws -> Bool {
        guard text.utf8.count <= 65536 else { throw ConfigurationError(L10n.text("terminal_paste_policy.the_clipboard_contents_exceed_64_kib_upload_a_file")) }
        guard !text.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\r" && $0 != "\t"
        }) else { throw ConfigurationError(L10n.text("terminal_paste_policy.paste_blocked_the_text_contains_esc_nul_or_other")) }
        return text.contains("\n") || text.contains("\r")
    }
}
