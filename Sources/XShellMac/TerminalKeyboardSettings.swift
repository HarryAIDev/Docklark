import AppKit
import SessionCore

struct TerminalKeyMapping: Codable, Equatable {
    let keyCode: UInt16
    let modifiers: [String]
    let text: String
    var flags: NSEvent.ModifierFlags {
        modifiers.reduce([]) { flags, name in
            flags.union(["control": .control, "option": .option, "shift": .shift, "command": .command][name] ?? [])
        }
    }
    static func parse(_ text: String) throws -> [Self] {
        guard text.utf8.count <= 65536, let data = text.data(using: .utf8),
              let mappings = try? JSONDecoder().decode([Self].self, from: data), mappings.count <= 64,
              mappings.allSatisfy({ $0.keyCode < 128 && !$0.text.isEmpty && $0.text.utf8.count <= 4096 &&
                  Set($0.modifiers).count == $0.modifiers.count &&
                  $0.modifiers.allSatisfy({ ["control", "option", "shift", "command"].contains($0) }) }) else {
            throw ConfigurationError(L10n.text("terminal_improvements.invalid_mapping"))
        }
        let keys = mappings.map { "\($0.keyCode):\($0.flags.rawValue)" }
        guard Set(keys).count == keys.count else { throw ConfigurationError(L10n.text("terminal_improvements.invalid_mapping")) }
        return mappings
    }
}

extension DocklarkTerminalView {
    private func keyboardFlag(_ key: String, default fallback: Bool) -> Bool {
        (keyboardDefaults.object(forKey: "Docklark.Keyboard." + key) as? Bool) ?? fallback
    }
    func extendKeyboardMenu(_ menu: NSMenu) {
        menu.addItem(.separator())
        for (key, fallback) in [("leftOption", true), ("rightOption", true), ("backspaceBS", false)] {
            let item = ActionMenuItem(L10n.text("terminal_improvements." + key)) { [weak self] in
                guard let self else { return }
                self.keyboardDefaults.set(!self.keyboardFlag(key, default: fallback), forKey: "Docklark.Keyboard." + key)
            }
            item.state = keyboardFlag(key, default: fallback) ? .on : .off; menu.addItem(item)
        }
        menu.addItem(ActionMenuItem(L10n.text("terminal_improvements.key_mappings")) { [weak self] in self?.editKeyMappings() })
    }
    func applyKeyboardPreferences(_ event: NSEvent) -> Bool {
        // NX_DEVICERALTKEYMASK from IOKit/IOLLEvent.h. Missing side bits use the left preference.
        let right = event.modifierFlags.rawValue & 0x40 != 0
        optionAsMetaKey = keyboardFlag(right ? "rightOption" : "leftOption", default: true)
        if event.type == .keyUp { return mappedKeyPresses.remove(event.keyCode) != nil }
        guard event.type == .keyDown, !hasMarkedText(), keyboardEnhancementFlags.isEmpty else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if let json = keyboardDefaults.string(forKey: "Docklark.Keyboard.Mappings"),
           let mappings = try? TerminalKeyMapping.parse(json),
           let mapping = mappings.first(where: { $0.keyCode == event.keyCode && $0.flags == flags }) {
            guard canPaste() else { return true }
            mappedKeyPresses.insert(event.keyCode); send(txt: mapping.text); return true
        }
        if event.keyCode == 51, flags.isEmpty, keyboardFlag("backspaceBS", default: false) {
            mappedKeyPresses.insert(event.keyCode); send([8]); return true
        }
        return false
    }
    private func editKeyMappings() {
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 180))
        input.isRichText = false; input.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        input.string = keyboardDefaults.string(forKey: "Docklark.Keyboard.Mappings") ?? "[]"
        let scroll = NSScrollView(frame: input.frame); scroll.documentView = input; scroll.hasVerticalScroller = true
        let alert = NSAlert(); alert.messageText = L10n.text("terminal_improvements.key_mappings")
        alert.informativeText = L10n.text("terminal_improvements.mapping_help")
        alert.accessoryView = scroll; alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = input
        while alert.runModal() == .alertFirstButtonReturn {
            do { _ = try TerminalKeyMapping.parse(input.string); keyboardDefaults.set(input.string, forKey: "Docklark.Keyboard.Mappings"); return }
            catch { message(L10n.text("terminal_improvements.invalid_mapping"), error.localizedDescription) }
        }
    }
}
