import AppKit

/// Window-owned navigation must never leak its press, repeats or release to a terminal.
@MainActor
final class WorkspaceTabKeyRouting {
    private var ownsPress = false
    private var invalidated = false
    private var lastEvent: NSEvent?

    func owns(_ keyCode: UInt16) -> Bool { keyCode == 48 && ownsPress }
    func invalidate() { invalidated = true }
    func reset() { ownsPress = false; invalidated = false; lastEvent = nil }

    func keyDown(_ event: NSEvent, in window: DocklarkWindow, isKeyWindow: Bool) -> Bool {
        guard event.type == .keyDown, event.keyCode == 48 else { return false }
        // AppKit can offer the same event through both key-equivalent and sendEvent paths.
        if let lastEvent, event === lastEvent ||
            (event.timestamp == lastEvent.timestamp && event.windowNumber == lastEvent.windowNumber &&
             event.modifierFlags == lastEvent.modifierFlags && event.isARepeat == lastEvent.isARepeat) {
            return true
        }
        let flags = event.modifierFlags.intersection([.control, .shift, .command, .option])
        let matches = flags == .control || flags == [.control, .shift]
        let workspace = window.windowController as? SessionWindowController
        let canNavigate = isKeyWindow && (event.window == nil || event.window === window) &&
            window.attachedSheet == nil && NSApp.modalWindow == nil &&
            RunLoop.current.currentMode != .eventTracking && workspace?.acceptsSessionMoves == true &&
            (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
        if event.isARepeat, ownsPress {
            // Releasing Control or leaving the window while holding Tab cannot turn
            // a navigation press into terminal input or navigate a different window.
            guard !invalidated, matches, canNavigate else { return true }
        } else {
            if !event.isARepeat { reset() }
            guard matches, canNavigate else { return false }
            guard !event.isARepeat else { return true }
            ownsPress = true
        }
        lastEvent = event
        workspace?.selectWindowRelative(flags.contains(.shift) ? -1 : 1)
        return true
    }

    func keyUp(_ event: NSEvent) -> Bool {
        guard event.type == .keyUp, owns(event.keyCode) else { return false }
        reset()
        return true
    }
}
