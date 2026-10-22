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
    let groupPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let modePicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let dangerButton = NSButton(checkboxWithTitle: L10n.text("catalog_store.dangerous_command_confirm_before_each_send"), target: nil, action: nil)
    let commandText = NSTextView(frame: NSRect(x: 0, y: 0, width: 540, height: 150))
    var requestGroupName: @MainActor (String?) -> String? = CommandGroupDialogs.name
    var runModal: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    var reportError: (String, String) -> Void = { message($0, $1) }

    init(store: CatalogStore, existing: QuickCommand? = nil, defaultGroup: String = CommandGroup.defaultName) {
        self.store = store
        let defaultGroup = store.value.allCommandGroups.contains(defaultGroup) ? defaultGroup : CommandGroup.defaultName
        current = existing ?? QuickCommand(group: defaultGroup)
        nameField.stringValue = current.name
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
        commandText.isRichText = false; commandText.allowsUndo = true; commandText.isAutomaticQuoteSubstitutionEnabled = false
        commandText.isAutomaticDashSubstitutionEnabled = false; commandText.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        commandText.isVerticallyResizable = true; commandText.isHorizontallyResizable = false
        commandText.autoresizingMask = [.width]; commandText.textContainer?.widthTracksTextView = true
        commandText.string = current.text
        let scroll = NSScrollView(frame: commandText.frame)
        scroll.hasVerticalScroller = true; scroll.documentView = commandText; scroll.borderType = .bezelBorder
        let grid = NSGridView(views: [[label(L10n.text("common.name")), nameField], [label(L10n.text("common.group")), groupRow],
            [label(L10n.text("common.send_mode")), modePicker], [label(L10n.text("catalog_store.confirmation")), dangerButton]])
        grid.columnSpacing = 10; grid.rowSpacing = 8; grid.column(at: 1).xPlacement = .fill
        grid.column(at: 0).width = L10n.language == .english ? 85 : 52
        grid.cell(atColumnIndex: 1, rowIndex: 2).xPlacement = .leading
        grid.cell(atColumnIndex: 1, rowIndex: 3).xPlacement = .leading
        let stack = NSStackView(views: [grid, scroll])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.frame = NSRect(x: 0, y: 0, width: 540, height: 290)
        grid.widthAnchor.constraint(equalToConstant: 540).isActive = true
        scroll.widthAnchor.constraint(equalToConstant: 540).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 150).isActive = true
        nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 380).isActive = true
        alert.messageText = L10n.text(existing == nil ? "catalog_store.new_quick_command" : "catalog_store.edit_quick_command")
        alert.informativeText = L10n.text("catalog_store.commands_are_saved_locally_do_not_include_passwords_private")
        alert.accessoryView = stack
        alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = nameField
    }

    var selectedGroup: String? { groupPicker.selectedItem?.representedObject as? String }

    @discardableResult
    func createGroup(_ name: String) -> Bool {
        guard store.modify({ try $0.addCommandGroup(name) }) else { return false }
        CommandGroupDialogs.populate(groupPicker, groups: store.value.allCommandGroups,
                                     selected: name.trimmingCharacters(in: .whitespacesAndNewlines))
        return true
    }

    func run() -> QuickCommand? {
        while runModal(alert) == .alertFirstButtonReturn {
            do {
                guard let group = selectedGroup, store.value.allCommandGroups.contains(group) else {
                    throw ConfigurationError(L10n.text("command_groups.missing"))
                }
                let value = QuickCommand(id: current.id, name: nameField.stringValue, group: group, text: commandText.string,
                    mode: CommandMode.allCases[max(0, modePicker.indexOfSelectedItem)], dangerous: dangerButton.state == .on)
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
