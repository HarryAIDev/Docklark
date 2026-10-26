import AppKit

/// PC-style editing aliases for native text controls, including shared field editors
/// in panels and alerts. Dispatch native actions so secure fields and specialized
/// editors (such as SFTP paths) retain their own clipboard behavior.
@MainActor
enum TextEditingShortcuts {
    @discardableResult
    static func route(_ event: NSEvent, window: NSWindow?, isKeyWindow: Bool,
                      modalWindow: NSWindow? = NSApp.modalWindow) -> Bool {
        guard event.type == .keyDown, isKeyWindow, let window,
              event.window == nil || event.window === window,
              window.attachedSheet == nil, belongsToModalWindow(window, modalWindow),
              RunLoop.current.currentMode != .eventTracking,
              let editor = window.firstResponder as? NSTextView, editor.window === window,
              editor.isSelectable, !editor.isHiddenOrHasHiddenAncestor, !editor.hasMarkedText() else { return false }
        if editor.isFieldEditor, let control = editor.delegate as? NSControl, !control.isEnabled { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = editingKey(event)
        guard flags == .control || (flags == [.control, .shift] && key == "z") else { return false }
        // The empty composer deliberately forwards Ctrl-C to its active terminal.
        if key == "c", let composer = editor as? CommandComposerView, composer.canForwardInterrupt { return false }
        switch key {
        case "a": editor.selectAll(nil)
        case "c": editor.copy(nil)
        case "v":
            guard editor.isEditable else { return false }
            editor.paste(nil)
        case "x":
            guard editor.isEditable else { return false }
            editor.cut(nil)
        case "z", "y":
            guard editor.isEditable else { return false }
            guard editor.allowsUndo else { return true }
            editor.breakUndoCoalescing()
            let redo = key == "y" || flags.contains(.shift)
            if redo { if editor.undoManager?.canRedo == true { editor.undoManager?.redo() } }
            else if editor.undoManager?.canUndo == true { editor.undoManager?.undo() }
        default: return false
        }
        return true
    }

    private static func belongsToModalWindow(_ window: NSWindow, _ modal: NSWindow?) -> Bool {
        guard let modal else { return true }
        var candidate: NSWindow? = window
        while let current = candidate {
            if current === modal { return true }
            candidate = current.sheetParent
        }
        return false
    }

    private static func editingKey(_ event: NSEvent) -> String? {
        // Control events can carry ASCII control codes instead of printable letters.
        let codes: [String: String] = ["\u{01}": "a", "\u{03}": "c", "\u{16}": "v", "\u{18}": "x", "\u{1a}": "z", "\u{19}": "y"]
        if let text = event.characters, let key = codes[text] { return key }
        return (event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers)?.lowercased()
    }
}
