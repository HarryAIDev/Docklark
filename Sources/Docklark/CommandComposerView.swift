import AppKit

@MainActor
final class CommandComposerView: NSTextView {
    var placeholder: String? { didSet { needsDisplay = true } }
    var homeAndEndMoveToLineBoundaries = false
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty, !hasMarkedText(), let placeholder {
            (placeholder as NSString).draw(in: bounds.insetBy(dx: textContainerInset.width + 4, dy: textContainerInset.height), withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.placeholderTextColor])
        }
    }
    private let draftUndoManager = UndoManager()
    override var undoManager: UndoManager? { draftUndoManager }
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Bool)?
    var onHistory: (() -> Void)?
    var onCompletion: (() -> Void)?
    var onDraftEdited: (() -> Void)?
    var onAttachmentPaste: ((NSPasteboard) -> Bool)?
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        guard onAttachmentPaste != nil else { return super.readablePasteboardTypes }
        return [.fileURL, .png, .tiff] + super.readablePasteboardTypes
    }
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if !hasMarkedText(), onAttachmentPaste?(pboard) == true { return true }
        return super.readSelection(from: pboard, type: type)
    }
    override func paste(_ sender: Any?) {
        if !hasMarkedText(), onAttachmentPaste?(NSPasteboard.general) == true { return }
        super.paste(sender)
    }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if onAttachmentPaste != nil, sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self, NSImage.self], options: [.urlReadingFileURLsOnly: true]) { return .copy }
        return super.draggingEntered(sender)
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if onAttachmentPaste?(sender.draggingPasteboard) == true { return true }
        return super.performDragOperation(sender)
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true; onDraftEdited?() }
    func resetUndoHistory() {
        breakUndoCoalescing()
        draftUndoManager.removeAllActions()
    }
    /// Programmatic changes start a new draft; undo must not restore another target's text.
    func replaceDraft(with text: String) {
        resetUndoHistory()
        string = text
        needsDisplay = true
        setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
    }
    // NSWindow's default undo actions use its own manager. Keep the native
    // responder-chain selectors, but route them to this draft's isolated history.
    @objc func undo(_ sender: Any?) {
        breakUndoCoalescing()
        if allowsUndo && isEditable && draftUndoManager.canUndo { draftUndoManager.undo() }
    }
    @objc func redo(_ sender: Any?) {
        breakUndoCoalescing()
        if allowsUndo && isEditable && draftUndoManager.canRedo { draftUndoManager.redo() }
    }
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(paste(_:)):
            if isEditable, onAttachmentPaste != nil, NSPasteboard.general.availableType(from: [.fileURL, .png, .tiff]) != nil { return true }
            return super.validateMenuItem(menuItem)
        case #selector(undo(_:)): return allowsUndo && isEditable && draftUndoManager.canUndo
        case #selector(redo(_:)): return allowsUndo && isEditable && draftUndoManager.canRedo
        default: return super.validateMenuItem(menuItem)
        }
    }
    /// Whitespace is still a draft. Never intercept editing or IME composition.
    var canForwardInterrupt: Bool { string.isEmpty && !hasMarkedText() }
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.keyCode == 15, flags == .control, let onHistory { onHistory(); return }
            if event.keyCode == 48, flags.isEmpty, let onCompletion { onCompletion(); return }
            if homeAndEndMoveToLineBoundaries, flags.isEmpty {
                switch (event.keyCode, event.specialKey) {
                case (115, _), (_, .home):
                    moveToBeginningOfLine(nil)
                    return
                case (119, _), (_, .end):
                    moveToEndOfLine(nil)
                    return
                default:
                    break
                }
            }
        }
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
