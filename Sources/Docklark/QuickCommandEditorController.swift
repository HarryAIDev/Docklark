import AppKit
import SessionCore

@MainActor
enum CommandGroupDialogs {
    static func name(_ existing: String?) -> String? {
        let field = NSTextField(string: existing ?? "")
        field.frame.size = NSSize(width: 420, height: 26)
        let alert = NSAlert()
        alert.messageText = L10n.text(existing == nil ? "command_groups.new" : "command_groups.rename")
        alert.informativeText = L10n.text("command_groups.name_hint")
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    static func populate(_ picker: NSPopUpButton, groups: [String], selected: String?) {
        picker.removeAllItems()
        if picker.menu == nil { picker.menu = NSMenu() }
        for name in groups {
            // addItem(withTitle:) can replace an item with the same displayed title.
            let item = NSMenuItem(title: CommandGroup.displayName(name), action: nil, keyEquivalent: "")
            item.representedObject = name; picker.menu?.addItem(item)
        }
        if let item = picker.itemArray.first(where: { $0.representedObject as? String == selected }) { picker.select(item) }
        else { picker.selectItem(at: 0) }
    }

    static func destination(_ groups: [String], title: String, detail: String, accept: String) -> String? {
        let alert = destinationAlert(groups, title: title, detail: detail, accept: accept)
        guard alert.runModal() == .alertFirstButtonReturn,
              let picker = alert.accessoryView as? NSPopUpButton else { return nil }
        return picker.selectedItem?.representedObject as? String
    }

    static func destinationAlert(_ groups: [String], title: String, detail: String, accept: String) -> NSAlert {
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 420, height: 28), pullsDown: false)
        populate(picker, groups: groups, selected: CommandGroup.defaultName)
        picker.setAccessibilityLabel(L10n.text("common.group"))
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail; alert.accessoryView = picker
        alert.addButton(withTitle: accept); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.buttons[0].isEnabled = !groups.isEmpty
        return alert
    }
}

@MainActor
final class QuickCommandEditorController {
    let store: CatalogStore
    let current: QuickCommand
    let alert = NSAlert()
    let nameField = NSTextField()
    let detailField = NSTextField()
    let pinnedButton = NSButton(checkboxWithTitle: toolText("固定在常用命令前方", "Pin before other commands"), target: nil, action: nil)
    let groupPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let modePicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let dangerButton = NSButton(checkboxWithTitle: L10n.text("catalog_store.dangerous_command_confirm_before_each_send"), target: nil, action: nil)
    let templateButton = NSButton(checkboxWithTitle: toolText("启用 {{name}} 参数模板", "Enable {{name}} parameters"), target: nil, action: nil)
    private var parameters: [CommandParameter] = []
    let commandText = NSTextView(frame: NSRect(x: 0, y: 0, width: 540, height: 150))
    var requestGroupName: @MainActor (String?) -> String? = CommandGroupDialogs.name
    var runModal: ((NSAlert) -> NSApplication.ModalResponse)?
    private var editorStack: NSStackView!
    var reportError: (String, String) -> Void = { message($0, $1) }

    init(store: CatalogStore, existing: QuickCommand? = nil, defaultGroup: String = CommandGroup.defaultName) {
        self.store = store
        let defaultGroup = store.value.allCommandGroups.contains(defaultGroup) ? defaultGroup : CommandGroup.defaultName
        current = existing ?? QuickCommand(group: defaultGroup)
        nameField.stringValue = current.name
        detailField.stringValue = current.detail ?? ""; pinnedButton.state = current.pinned == true ? .on : .off
        CommandGroupDialogs.populate(groupPicker, groups: store.value.allCommandGroups, selected: current.group)
        groupPicker.identifier = NSUserInterfaceItemIdentifier("Docklark.CommandGroup.Picker")
        groupPicker.setAccessibilityLabel(L10n.text("common.group"))
        let add = ActionButton(L10n.text("command_groups.new")) { [weak self] in
            guard let self, let name = self.requestGroupName(nil) else { return }
            self.createGroup(name)
        }
        add.identifier = NSUserInterfaceItemIdentifier("Docklark.CommandGroup.Add")
        let groupRow = NSStackView(views: [groupPicker, add]); groupRow.spacing = 8; groupRow.distribution = .fill
        groupPicker.widthAnchor.constraint(greaterThanOrEqualToConstant: 230).isActive = true
        groupPicker.setContentHuggingPriority(.defaultLow, for: .horizontal)
        add.setContentCompressionResistancePriority(.required, for: .horizontal)
        modePicker.addItems(withTitles: CommandMode.allCases.map(\.title))
        modePicker.selectItem(at: CommandMode.allCases.firstIndex(of: current.mode) ?? 0)
        dangerButton.state = current.dangerous ? .on : .off
        templateButton.state = current.templateEnabled == true ? .on : .off; parameters = current.parameters ?? []
        let parameterSettings = ActionButton(toolText("参数设置…", "Parameter settings…")) { [weak self] in self?.configureParameters() }
        let templateRow = NSStackView(views: [templateButton, parameterSettings]); templateRow.spacing = 8
        commandText.isRichText = false; commandText.allowsUndo = true; commandText.isAutomaticQuoteSubstitutionEnabled = false
        commandText.isAutomaticDashSubstitutionEnabled = false; commandText.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        commandText.isVerticallyResizable = true; commandText.isHorizontallyResizable = false
        commandText.autoresizingMask = [.width]; commandText.textContainer?.widthTracksTextView = true
        commandText.string = current.text
        if current.secretReference != nil { commandText.string = toolText("敏感值保存在本地加密库。这里仅编辑名称和分组。", "The value is in the encrypted vault. Edit only its name and group here."); commandText.isEditable = false; modePicker.isEnabled = false; templateButton.isEnabled = false }
        let scroll = NSScrollView(frame: commandText.frame)
        scroll.hasVerticalScroller = true; scroll.documentView = commandText; scroll.borderType = .bezelBorder
        let grid = NSGridView(views: [[label(L10n.text("common.name")), nameField], [label(toolText("说明", "Description")), detailField], [label(L10n.text("common.group")), groupRow],
            [label(L10n.text("common.send_mode")), modePicker], [label(L10n.text("catalog_store.confirmation")), dangerButton], [label(toolText("参数", "Parameters")), templateRow]])
        grid.columnSpacing = 10; grid.rowSpacing = 8; grid.column(at: 1).xPlacement = .fill
        grid.column(at: 0).width = L10n.language == .english ? 85 : 52
        grid.cell(atColumnIndex: 1, rowIndex: 3).xPlacement = .leading
        grid.cell(atColumnIndex: 1, rowIndex: 4).xPlacement = .leading
        let stack = NSStackView(views: [grid, pinnedButton, scroll]); editorStack = stack
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.frame = NSRect(x: 0, y: 0, width: 540, height: 326)
        grid.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        alert.messageText = L10n.text(existing == nil ? "catalog_store.new_quick_command" : "catalog_store.edit_quick_command")
        alert.informativeText = L10n.text("catalog_store.commands_are_saved_locally_do_not_include_passwords_private")
        alert.accessoryView = stack
        alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = nameField
    }

    private func configureParameters() {
        let names = CommandTemplate.names(in: commandText.string)
        guard !names.isEmpty else { reportError(toolText("没有参数", "No parameters"), toolText("使用独立、未加引号的 {{name}} 占位符。", "Use standalone, unquoted {{name}} placeholders.")); return }
        let controls = names.map { name -> (String, NSButton, NSButton) in
            let raw = NSButton(checkboxWithTitle: toolText("原文脚本", "Raw script"), target: nil, action: nil)
            let secret = NSButton(checkboxWithTitle: toolText("敏感（不保存值）", "Sensitive (values not saved)"), target: nil, action: nil)
            raw.state = parameters.first(where: { $0.name == name })?.raw == true ? .on : .off
            secret.state = parameters.first(where: { $0.name == name })?.sensitive == true ? .on : .off
            return (name, raw, secret)
        }
        let alert = NSAlert(); alert.messageText = toolText("参数设置", "Parameter settings")
        alert.informativeText = toolText("默认将参数作为 shell 参数转义。原文脚本允许执行输入的脚本。", "Values are shell-quoted by default. Raw script parameters execute their input as script.")
        alert.accessoryView = NSGridView(views: controls.map { [label($0.0), $0.1, $0.2] })
        alert.addButton(withTitle: toolText("保存", "Save")); alert.addButton(withTitle: toolText("取消", "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn { parameters = controls.map { CommandParameter(name: $0.0, raw: $0.1.state == .on, sensitive: $0.2.state == .on) } }
    }
    var selectedGroup: String? { groupPicker.selectedItem?.representedObject as? String }

    @discardableResult
    func createGroup(_ name: String) -> Bool {
        guard store.modify({ try $0.addCommandGroup(name) }) else { return false }
        CommandGroupDialogs.populate(groupPicker, groups: store.value.allCommandGroups,
                                     selected: name.trimmingCharacters(in: .whitespacesAndNewlines))
        return true
    }

    func prepareNativeEditor() -> WorkbenchForm {
            let native = WorkbenchForm(title: alert.messageText, size: NSSize(width: 800, height: 640))
            native.body.addArrangedSubview(NSTextField(wrappingLabelWithString: alert.informativeText))
            alert.accessoryView = nil; native.body.addArrangedSubview(editorStack)
            editorStack.widthAnchor.constraint(equalTo: native.body.widthAnchor).isActive = true
            native.window?.initialFirstResponder = nameField; return native
    }
    func run() -> QuickCommand? {
        let form = runModal == nil ? prepareNativeEditor() : nil
        while (runModal?(alert) ?? (form?.run() == true ? .alertFirstButtonReturn : .alertSecondButtonReturn)) == .alertFirstButtonReturn {
            do {
                guard let group = selectedGroup, store.value.allCommandGroups.contains(group) else {
                    throw ConfigurationError(L10n.text("command_groups.missing"))
                }
                var value = QuickCommand(id: current.id, name: nameField.stringValue, group: group, text: commandText.string,
                    mode: CommandMode.allCases[max(0, modePicker.indexOfSelectedItem)], dangerous: dangerButton.state == .on)
                value.templateEnabled = templateButton.state == .on ? true : nil
                value.parameters = value.templateEnabled == true ? CommandTemplate.names(in: value.text).map { name in parameters.first(where: { $0.name == name }) ?? CommandParameter(name: name) } : nil
                value.detail = detailField.stringValue.isEmpty ? nil : detailField.stringValue; value.pinned = pinnedButton.state == .on ? true : current.pinned == nil ? nil : false
                if let secret = current.secretReference { value.secretReference = secret; value.text = ""; value.mode = .send; value.templateEnabled = nil; value.parameters = nil }
                try value.validate(); return value
            } catch {
                reportError(L10n.text("catalog_store.invalid_command_configuration"), error.localizedDescription)
                CommandGroupDialogs.populate(groupPicker, groups: store.value.allCommandGroups, selected: selectedGroup)
            }
        }
        return nil
    }
}

@MainActor
func editCommand(store: CatalogStore, existing: QuickCommand? = nil, defaultGroup: String = CommandGroup.defaultName) -> QuickCommand? {
    QuickCommandEditorController(store: store, existing: existing, defaultGroup: defaultGroup).run()
}
