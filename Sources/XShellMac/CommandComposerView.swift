import AppKit

@MainActor
final class CommandComposerView: NSTextView {
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Bool)?
    /// Whitespace is still a draft. Never intercept editing or IME composition.
    var canForwardInterrupt: Bool { string.isEmpty && !hasMarkedText() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, !hasMarkedText(), onCancel?() == true { return }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, !hasMarkedText(),
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if !event.isARepeat { onSubmit?() }
            return
        }
        // In particular, an IME's Return must commit composition before another
        // Return can submit. Shift-Return stays an ordinary editor line break.
        super.keyDown(with: event)
    }
}
