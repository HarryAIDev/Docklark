import SessionCore
import AppKit
import SwiftTerm

/// A host compatibility policy, separate from the remote application's cursor mode.
enum DocklarkKeypadMode: String { case numeric, application }

extension DocklarkTerminalView {
    var keypadMode: DocklarkKeypadMode {
        get { DocklarkKeypadMode(rawValue: keyboardDefaults.string(forKey: "Docklark.Keyboard.KeypadMode") ?? "") ?? .numeric }
        set { keyboardDefaults.set(newValue.rawValue, forKey: "Docklark.Keyboard.KeypadMode") }
    }
    func makeKeyboardMenu() -> NSMenuItem {
        let item = NSMenuItem(title: L10n.text("workspace_menu_definition.terminal_keyboard"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: item.title); menu.autoenablesItems = false
        for (title, mode) in [(L10n.text("terminal_key_routing.numeric_recommended"), DocklarkKeypadMode.numeric), (L10n.text("terminal_key_routing.follow_remote_application_mode"), .application)] {
            let entry = menu.addItem(withTitle: title, action: #selector(changeKeypadMode(_:)), keyEquivalent: "")
            entry.target = self; entry.representedObject = mode.rawValue
            entry.state = keypadMode == mode ? .on : .off
        }
        extendKeyboardMenu(menu)
        item.submenu = menu; return item
    }
    @objc private func changeKeypadMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = DocklarkKeypadMode(rawValue: raw) else { return }
        keypadMode = mode
    }
    /// Intercept only events delivered to the focused terminal by DocklarkWindow.
    /// No global hook, Vim-specific text substitution, or changes to remote TERM/vimrc.
    func routePhysicalTerminalKey(_ event: NSEvent) -> Bool {
        if applyKeyboardPreferences(event) { return true }
        if event.type == .keyUp {
            guard let scalar = navigationKeyPresses.removeValue(forKey: event.keyCode),
                  let normalized = normalizedNavigation(event, scalar: scalar) else { return false }
            // Keep press/release identity consistent even if Fn is released first.
            keyUp(with: normalized)
            return true
        }
        guard event.type == .keyDown, !event.modifierFlags.contains(.command), !hasMarkedText() else { return false }
        if let scalar = navigationScalar(event), let normalized = normalizedNavigation(event, scalar: scalar) {
            navigationKeyPresses[event.keyCode] = scalar
            selectNone()
            // The dependency still owns DECCKM, modifiers and negotiated Kitty encoding.
            keyDown(with: normalized)
            return true
        }
        guard keypadMode == .numeric, keyboardEnhancementFlags.isEmpty,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let allowed = Self.keypadCharacters[event.keyCode],
              let text = event.characters, text.count == 1, allowed.contains(text) else { return false }
        selectNone()
        send(txt: text == "\u{03}" || event.keyCode == 76 ? "\r" : text)
        return true
    }
    private static let keypadCharacters: [UInt16: Set<String>] = [
        // Carbon virtual key codes: classify physical keypad keys, never numericPad alone.
        82: ["0"], 83: ["1"], 84: ["2"], 85: ["3"], 86: ["4"], 87: ["5"],
        88: ["6"], 89: ["7"], 91: ["8"], 92: ["9"], 65: [".", ","],
        67: ["*"], 69: ["+"], 75: ["/"], 78: ["-"], 81: ["="], 76: ["\r", "\u{03}"]
    ]
    private func navigationScalar(_ event: NSEvent) -> UInt32? {
        switch event.keyCode {
        case 115: return UInt32(NSHomeFunctionKey)
        case 119: return UInt32(NSEndFunctionKey)
        case 114: return UInt32(NSInsertFunctionKey) // PC Insert is often reported as Help on macOS.
        case 117: return UInt32(NSDeleteFunctionKey)
        case 116: return UInt32(NSPageUpFunctionKey)
        case 121: return UInt32(NSPageDownFunctionKey)
        default: break
        }
        // Do not relabel the actual keypad when NumLock is off. Fn navigation on
        // compact keyboards can instead arrive with a regular arrow's physical code.
        guard Self.keypadCharacters[event.keyCode] == nil, event.keyCode != 71,
              let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first?.value else { return nil }
        if scalar == UInt32(NSHelpFunctionKey) { return UInt32(NSInsertFunctionKey) }
        return [NSHomeFunctionKey, NSEndFunctionKey, NSInsertFunctionKey, NSDeleteFunctionKey,
                NSPageUpFunctionKey, NSPageDownFunctionKey].map(UInt32.init).contains(scalar) ? scalar : nil
    }
    private func normalizedNavigation(_ event: NSEvent, scalar: UInt32) -> NSEvent? {
        guard let scalar = UnicodeScalar(scalar) else { return nil }
        let text = String(scalar)
        return NSEvent.keyEvent(with: event.type, location: event.locationInWindow,
            modifierFlags: event.modifierFlags.subtracting([.numericPad, .help]).union(.function),
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: event.isARepeat, keyCode: event.keyCode)
    }
}
