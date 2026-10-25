import AppKit
import SessionCore

@MainActor
final class KeyRecorder: NSButton {
    var recorded: (UInt16, [String], String)?
    override var acceptsFirstResponder: Bool { true }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, window?.makeFirstResponder(self) == true else { return false }
        title = toolText("请按组合键…", "Press a shortcut…"); return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return false }; keyDown(with: event); return true
    }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); title = toolText("请按组合键…", "Press a shortcut…") }
    override func keyDown(with event: NSEvent) {
        guard !event.isARepeat else { return }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let modifiers = [(NSEvent.ModifierFlags.control, "control", "⌃"), (.option, "option", "⌥"), (.shift, "shift", "⇧"), (.command, "command", "⌘")]
        let names = modifiers.filter { flags.contains($0.0) }.map(\.1)
        let label = modifiers.filter { flags.contains($0.0) }.map(\.2).joined() + (event.charactersIgnoringModifiers?.uppercased() ?? "#\(event.keyCode)")
        recorded = (event.keyCode, names, label); title = label
    }
}

@MainActor
enum KeyMappingEditor {
    static func edit(defaults: UserDefaults) {
        var mappings = (try? TerminalKeyMapping.parse(defaults.string(forKey: "Docklark.Keyboard.Mappings") ?? "[]")) ?? []
        let form = WorkbenchForm(title: toolText("终端键位", "Terminal keys"), size: NSSize(width: 780, height: 560))
        let picker = NSPopUpButton(), preview = NSTextView(); preview.isEditable = false
        func label(_ mapping: TerminalKeyMapping) -> String { mapping.keyLabel ?? (mapping.modifiers.joined(separator: "+") + "+#\(mapping.keyCode)") }
        func reload(_ index: Int = 0) {
            picker.removeAllItems(); picker.addItems(withTitles: mappings.map(label))
            if !mappings.isEmpty { picker.selectItem(at: min(index, mappings.count - 1)) }
            preview.string = mappings.map { label($0) + "  →  " + ($0.command.flatMap(WorkspaceMenuCommand.init(rawValue:))?.title ?? $0.text.debugDescription) }.joined(separator: "\n")
        }
        form.addRow(toolText("已有映射", "Mappings"), picker)
        let add = ActionButton(toolText("添加", "Add")) { if let value = editMapping(nil, others: mappings) { mappings.append(value); reload(mappings.count - 1) } }
        let edit = ActionButton(toolText("编辑", "Edit")) { let index = picker.indexOfSelectedItem; if mappings.indices.contains(index), let value = editMapping(mappings[index], others: mappings.enumerated().filter { $0.offset != index }.map(\.element)) { mappings[index] = value; reload(index) } }
        let remove = ActionButton(toolText("移除", "Remove")) { let index = picker.indexOfSelectedItem; if mappings.indices.contains(index) { mappings.remove(at: index); reload() } }
        form.body.addArrangedSubview(NSStackView(views: [add, edit, remove])); form.addText(preview)
        form.body.addArrangedSubview(NSTextField(wrappingLabelWithString: toolText("应用和系统保留键优先；中文选字期间不触发映射。终端协商增强键盘协议时保持其原有按键行为。", "Application and system shortcuts take precedence. Mappings do not run during IME composition. Negotiated enhanced keyboard protocols keep their original behavior.")))
        reload()
        form.validate = { _ = try TerminalKeyMapping.parse(String(decoding: JSONEncoder().encode(mappings), as: UTF8.self)) }
        if form.run(), let data = try? JSONEncoder().encode(mappings) { defaults.set(String(decoding: data, as: UTF8.self), forKey: "Docklark.Keyboard.Mappings") }
    }
    private static func editMapping(_ existing: TerminalKeyMapping?, others: [TerminalKeyMapping]) -> TerminalKeyMapping? {
        let form = WorkbenchForm(title: toolText("按键与动作", "Key and action"))
        let recorder = KeyRecorder(title: existing?.keyLabel ?? toolText("点击录入组合键", "Click to record shortcut"), target: nil, action: nil)
        if let existing { recorder.recorded = (existing.keyCode, existing.modifiers, existing.keyLabel ?? "#\(existing.keyCode)") }
        recorder.bezelStyle = .rounded; recorder.setAccessibilityLabel(toolText("录入按键", "Record shortcut"))
        let type = NSPopUpButton(); type.addItems(withTitles: [toolText("发送文本", "Send text"), toolText("应用动作", "Application action")]); type.selectItem(at: existing?.command == nil ? 0 : 1)
        let command = NSPopUpButton(); for item in WorkspaceMenuCommand.allCases { command.addItem(withTitle: item.title); command.lastItem?.representedObject = item.rawValue }
        if let item = command.itemArray.first(where: { $0.representedObject as? String == existing?.command }) { command.select(item) }
        let text = NSTextField(string: existing?.text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\u{1b}", with: "\\e").replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\t", with: "\\t") ?? "")
        form.addRow(toolText("组合键", "Shortcut"), recorder); form.addRow(toolText("类型", "Type"), type)
        form.addRow(toolText("文本", "Text"), text); form.addRow(toolText("应用动作", "Action"), command)
        form.body.addArrangedSubview(NSTextField(wrappingLabelWithString: toolText("文本可使用 \\e、\\n、\\r、\\t 和 \\\\。请勿在按键映射中保存密码。", "Text supports \\e, \\n, \\r, \\t and \\\\. Do not save passwords in key mappings.")))
        var result: TerminalKeyMapping?
        form.validate = {
            guard let (code, modifiers, label) = recorder.recorded else { throw ConfigurationError("请录入组合键 / Record a shortcut") }
            if modifiers.contains("command"), [12, 4, 48, 49, 8, 9, 7, 0, 6].contains(code) || modifiers.contains("control") && code == 8 { throw ConfigurationError("该按键由系统或终端保留 / This shortcut is reserved") }
            guard !others.contains(where: { $0.keyCode == code && Set($0.modifiers) == Set(modifiers) }) else { throw ConfigurationError("组合键已被使用 / Shortcut already assigned") }
            var value = TerminalKeyMapping(keyCode: code, modifiers: modifiers, text: type.indexOfSelectedItem == 1 ? "action" : try decode(text.stringValue))
            value.command = type.indexOfSelectedItem == 1 ? command.selectedItem?.representedObject as? String : nil; value.keyLabel = label
            _ = try TerminalKeyMapping.parse(String(decoding: JSONEncoder().encode([value]), as: UTF8.self)); result = value
        }
        return form.run() ? result : nil
    }
    private static func decode(_ input: String) throws -> String {
        var output = "", escaped = false
        for character in input {
            if escaped {
                guard let value = [Character("e"): "\u{1b}", "n": "\n", "r": "\r", "t": "\t", "\\": "\\"][character] else { throw ConfigurationError("无效转义 / Invalid escape") }
                output += value; escaped = false
            } else if character == "\\" { escaped = true } else { output.append(character) }
        }
        guard !escaped else { throw ConfigurationError("未完成的转义 / Incomplete escape") }; return output
    }
}
