import AppKit
import SessionCore

enum TerminalInterruptOrigin: String { case terminal, composer }

@MainActor
protocol TerminalInterruptReceiver: AnyObject {
    /// Emits through the terminal's negotiated keyboard encoder, not text paste.
    func forwardInterrupt(origin: TerminalInterruptOrigin, emit: () -> Void) -> Bool
}

@MainActor
enum TerminalInterruptRouting {
    static func isControlC(_ event: NSEvent) -> Bool {
        isC(event, modifiers: .control)
    }
    static func isCommandC(_ event: NSEvent) -> Bool {
        isC(event, modifiers: .command)
    }
    private static func isC(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == modifiers else { return false }
        if event.characters == "\u{03}" { return true }
        let character = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers
        if character?.lowercased() == "c" { return true }
        // Respect Latin layouts (including Dvorak); only fall back for an IME
        // or non-Latin character with no AppKit control translation.
        return event.keyCode == 8 && (character?.isEmpty != false ||
            character?.unicodeScalars.allSatisfy { $0.value > 127 } == true)
    }
    /// Command-C without a selection is the same terminal action as Control-C,
    /// including Kitty press/release modifiers. Never encode it as Super-C.
    static func controlCEvent(from event: NSEvent) -> NSEvent? {
        NSEvent.keyEvent(with: event.type, location: event.locationInWindow, modifierFlags: .control,
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
            characters: "\u{03}", charactersIgnoringModifiers: "c", isARepeat: event.isARepeat, keyCode: event.keyCode)
    }
}

@MainActor
final class TerminalInterruptPress {
    weak var terminal: DocklarkTerminalView?
    let generation: UUID?
    var interruptWasForwarded = false
    init(terminal: DocklarkTerminalView, generation: UUID?) {
        self.terminal = terminal; self.generation = generation
    }
}

extension SSHSession: TerminalInterruptReceiver {
    func forwardInterrupt(origin: TerminalInterruptOrigin, emit: () -> Void) -> Bool {
        let fields = ["session_id": id.uuidString, "generation": inputGeneration.uuidString,
            "origin": origin.rawValue, "state": String(describing: state),
            "enhanced_keyboard": String(!terminal.keyboardEnhancementFlags.isEmpty)]
        RuntimeLog.shared.debug("terminal", "interrupt_requested", fields: fields)
        if isTransferring {
            // Use the existing cancellation confirmation and disconnect policy;
            // an ordinary control byte must never enter binary transfer data.
            let cancelled = cancelTransfer()
            RuntimeLog.shared.record(.info, "terminal", "interrupt_transfer_cancellation",
                fields: fields.merging(["confirmed": String(cancelled)]) { _, new in new })
            return false
        }
        guard canAcceptInput, origin != .composer || canSendCommands else {
            RuntimeLog.shared.record(.warning, "terminal", "interrupt_input_rejected", fields: fields)
            return false
        }
        emit()
        // This is input dispatch, not proof that a remote foreground job exited.
        RuntimeLog.shared.debug("terminal", "interrupt_dispatched", fields: fields)
        return true
    }
}
