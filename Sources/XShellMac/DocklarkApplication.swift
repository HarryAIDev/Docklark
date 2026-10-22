import AppKit

/// PC Insert may arrive as macOS Help. Route it before NSApplication's default
/// help dispatch, with the same focus/modal checks as the terminal window.
@MainActor
final class DocklarkApplication: NSApplication {
    override func sendEvent(_ event: NSEvent) {
        if TextEditingShortcuts.route(event, window: keyWindow, isKeyWindow: true) { return }
        if Self.routeTerminalInterruptRelease(event, window: keyWindow as? DocklarkWindow, isKeyWindow: true) { return }
        if Self.routeTerminalInsert(event, window: keyWindow as? DocklarkWindow, isKeyWindow: true) { return }
        super.sendEvent(event)
    }

    /// AppKit can swallow keyUp while Command is held. Deliver only releases
    /// whose press was already owned by our interrupt, arrow or tab-switch route.
    @discardableResult
    static func routeTerminalInterruptRelease(_ event: NSEvent, window: DocklarkWindow?, isKeyWindow: Bool) -> Bool {
        guard event.type == .keyUp, let window, isKeyWindow,
              event.window == nil || event.window === window,
              window.hasInterruptPress(event.keyCode) || window.hasArrowPress(event.keyCode) ||
                window.hasTabSwitchPress(event.keyCode) else { return false }
        return window.routeKeyRelease(event, isKeyWindow: isKeyWindow)
    }

    @discardableResult
    static func routeTerminalInsert(_ event: NSEvent, window: DocklarkWindow?, isKeyWindow: Bool) -> Bool {
        guard let window, isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil,
              event.window == nil || event.window === window else { return false }
        let key: NSEvent
        if event.type == .flagsChanged, event.keyCode == 114 {
            // Some PC keyboard drivers expose the Help usage as a flag transition.
            let type: NSEvent.EventType = event.modifierFlags.contains(.help) ? .keyDown : .keyUp
            let text = String(UnicodeScalar(NSInsertFunctionKey)!)
            guard let normalized = NSEvent.keyEvent(with: type, location: event.locationInWindow,
                modifierFlags: event.modifierFlags.subtracting(.help).union(.function), timestamp: event.timestamp,
                windowNumber: event.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: event.keyCode) else { return false }
            key = normalized
        } else {
            guard event.type == .keyDown || event.type == .keyUp else { return false }
            let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first?.value
            guard event.keyCode == 114 || scalar == UInt32(NSInsertFunctionKey) || scalar == UInt32(NSHelpFunctionKey) else { return false }
            key = event
        }
        if key.type == .keyUp { return window.routeKeyRelease(key, isKeyWindow: isKeyWindow) }
        guard let terminal = window.firstResponder as? DocklarkTerminalView,
              !terminal.hasMarkedText(), !key.modifierFlags.contains(.command) else { return false }
        // A driver can send both a Help flag and a keyDown for one physical press.
        if !key.isARepeat, window.hasNavigationPress(key.keyCode) { return true }
        return window.routeShortcut(key, isKeyWindow: isKeyWindow)
    }
}
