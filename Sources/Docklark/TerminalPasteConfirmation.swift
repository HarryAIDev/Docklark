import AppKit
import SessionCore

@MainActor
private final class TerminalPastePreviewTextView: NSTextView {
    // AppKit's automatic key-view focus scrolls the tall read-only document to its
    // middle. Keep mouse selection available without making it an initial focus target.
    override var canBecomeKeyView: Bool { false }
}

@MainActor
enum TerminalPasteConfirmation {
    static func confirm(_ text: String, sessionLabel: String) -> Bool {
        // Clipboard contents may include credentials; record only the dialog outcome.
        let trace = RuntimeTrace("ui", "confirmation_dialog")
        let accepted = makeAlert(text, sessionLabel: sessionLabel).runModal() == .alertFirstButtonReturn
        trace.finish(accepted ? "accepted" : "cancelled")
        return accepted
    }

    static func makeAlert(_ text: String, sessionLabel: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L10n.text("docklark_terminal_view.paste_multiple_lines_into", sessionLabel)
        alert.informativeText = L10n.text("docklark_terminal_view.this_text_contains_newlines_and_may_execute_multiple_commands")

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 280))
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = false; scroll.borderType = .bezelBorder

        let preview = TerminalPastePreviewTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        preview.isEditable = false; preview.isSelectable = true; preview.isRichText = false
        preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        preview.textColor = .labelColor; preview.backgroundColor = .textBackgroundColor
        preview.textContainerInset = NSSize(width: 8, height: 8)
        preview.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        preview.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        preview.isVerticallyResizable = true; preview.isHorizontallyResizable = false
        preview.autoresizingMask = .width
        preview.textContainer?.widthTracksTextView = true
        preview.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        preview.setAccessibilityLabel(L10n.text("docklark_terminal_view.paste_preview"))
        scroll.documentView = preview
        // The paste policy already caps accepted input at 64 KiB. Keep every character
        // so the user can inspect the exact payload, including its final line.
        preview.string = text
        preview.sizeToFit()
        // Keep both the initial selection and viewport at the start of the payload.
        preview.setSelectedRange(NSRange(location: 0, length: 0))
        preview.scrollRangeToVisible(NSRange(location: 0, length: 0))
        alert.accessoryView = scroll
        alert.addButton(withTitle: L10n.text("docklark_terminal_view.paste"))
        alert.addButton(withTitle: L10n.text("common.cancel"))
        return alert
    }
}
