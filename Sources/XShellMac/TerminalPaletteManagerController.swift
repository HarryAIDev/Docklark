import AppKit
import SessionCore
import SwiftTerm

@MainActor
final class PalettePreviewTerminal: TerminalView {
    static func onboardingSample(using localizer: Localizer, palette: TerminalPalette) -> String {
        func rgb(_ value: UInt32) -> String { "\((value >> 16) & 255);\((value >> 8) & 255);\(value & 255)" }
        var text = "\u{1b}[32mdemo@docklark\u{1b}[0m:~ $ echo Docklark\r\n"
        text += localizer.text("onboarding.text_normal") + "  \u{1b}[1m" + localizer.text("onboarding.text_bold") + "\u{1b}[0m  \u{1b}[4m" + localizer.text("onboarding.text_underline") + "\u{1b}[0m\r\n"
        text += "\u{1b}[32m" + localizer.text("onboarding.preview_ready") + "\u{1b}[0m  \u{1b}[33m" + localizer.text("onboarding.warning") + "\u{1b}[0m  \u{1b}[31m" + localizer.text("onboarding.error") + "\u{1b}[0m\r\n"
        for base in [30, 90] {
            for index in 0..<8 { text += "\u{1b}[\(base + index)m ▰ \(index) " }
            text += "\u{1b}[0m\r\n"
        }
        text += "\u{1b}[38;2;\(rgb(palette.selectionForeground))m\u{1b}[48;2;\(rgb(palette.selectionBackground))m "
            + localizer.text("onboarding.preview_selection") + " \u{1b}[0m\r\n$ "
        return text
    }
    // No process or terminal delegate is attached: input is never sent anywhere.
    static let sample: String = {
        var text = "Normal  \u{1b}[1mBold\u{1b}[0m  \u{1b}[4mUnderline\u{1b}[0m  \u{1b}[7mReversed\u{1b}[0m\r\n"
        let names = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]
        for base in [30, 90] {
            for (index, name) in names.enumerated() { text += "\u{1b}[\(base + index)m\(name.padding(toLength: 9, withPad: " ", startingAt: 0))" }
            text += "\u{1b}[0m\r\n"
        }
        text += L10n.text("palette.preview_status")
        text += L10n.text("palette.preview_colors")
        return text
    }()
}

@MainActor
final class TerminalPaletteManagerController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private unowned let settings: TerminalColorSettings
    let preview = PalettePreviewTerminal(frame: NSRect(x: 0, y: 0, width: 900, height: 170))
    let table = NSTableView()
    let nameField = NSTextField()
    private let hint = label("", small: true)
    private var saveButton: NSButton!
    private var deleteButton: NSButton!
    private(set) var draft: TerminalPalette
    private var original: TerminalPalette?
    private var entries: [TerminalPalette] = []
    private var loading = false
    private var roleEditors: [ColorValueEditor] = []
    private var ansiEditors: [ColorValueEditor] = []
    private static let roles: [(String, WritableKeyPath<TerminalPalette, UInt32>)] = [
        (L10n.text("terminal_palette_manager_controller.default_text"), \.foreground), (L10n.text("terminal_palette_manager_controller.terminal_background"), \.background), (L10n.text("terminal_palette_manager_controller.cursor"), \.cursor),
        (L10n.text("terminal_palette_manager_controller.cursor_text"), \.cursorText), (L10n.text("terminal_palette_manager_controller.selected_text"), \.selectionForeground), (L10n.text("terminal_palette_manager_controller.selection_background"), \.selectionBackground)
    ]
    var hasUnsavedChanges: Bool {
        !draft.isBuiltIn && (draft != original || roleEditors.contains { !$0.isValid } || ansiEditors.contains { !$0.isValid })
    }
    init(settings: TerminalColorSettings) {
        self.settings = settings; draft = settings.resolved(); original = draft
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 720),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.text("terminal_palette_manager_controller.manage_terminal_color_schemes"); window.isReleasedWhenClosed = false; window.delegate = self
        buildInterface(); load(draft); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(settings:)") }
    private func buildInterface() {
        guard let root = window?.contentView else { return }
        preview.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        preview.feed(text: PalettePreviewTerminal.sample)
        preview.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(preview)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("scheme")); column.title = L10n.text("terminal_palette_manager_controller.color_schemes"); column.width = 180
        table.addTableColumn(column); table.headerView = nil; table.rowHeight = 28
        table.dataSource = self; table.delegate = self; table.allowsEmptySelection = false
        let list = NSScrollView(); list.documentView = table; list.hasVerticalScroller = true; list.borderType = .bezelBorder
        let create = ActionButton(L10n.text("terminal_palette_manager_controller.new")) { [weak self] in self?.createPalette(copySelected: false) }
        let copy = ActionButton(L10n.text("common.duplicate")) { [weak self] in self?.createPalette(copySelected: true) }
        deleteButton = ActionButton(L10n.text("common.delete")) { [weak self] in self?.deleteSelected() }
        let listButtons = NSStackView(views: [create, copy, deleteButton]); listButtons.spacing = 6
        let left = NSStackView(views: [list, listButtons]); left.orientation = .vertical; left.alignment = .leading; left.spacing = 10
        list.widthAnchor.constraint(equalToConstant: 204).isActive = true
        list.heightAnchor.constraint(equalToConstant: 383).isActive = true
        nameField.delegate = self
        let nameRow = NSStackView(views: [label(L10n.text("terminal_palette_manager_controller.scheme_name")), nameField]); nameRow.spacing = 10
        nameField.widthAnchor.constraint(equalToConstant: 470).isActive = true
        var roleRows: [[NSView]] = []
        for index in stride(from: 0, to: Self.roles.count, by: 2) {
            var row: [NSView] = []
            for offset in index..<(index + 2) {
                let (title, key) = Self.roles[offset], editor = ColorValueEditor(draft[keyPath: Self.roles[offset].1])
                editor.onChange = { [weak self] value in
                    guard let self else { return }; self.draft[keyPath: key] = value; self.updatePreview()
                }
                roleEditors.append(editor); row += [label(title), editor]
            }
            roleRows.append(row)
        }
        let roles = NSGridView(views: roleRows); roles.columnSpacing = 14; roles.rowSpacing = 8
        roles.rowAlignment = .none; roles.xPlacement = .leading; roles.yPlacement = .center
        let ansiHeading = label(L10n.text("terminal_palette_manager_controller.ansi_16_colors_normal_bright"), small: true)
        let colorNames = [L10n.text("terminal_palette_manager_controller.black"), L10n.text("common.red"), L10n.text("common.green"), L10n.text("common.yellow"), L10n.text("common.blue"), L10n.text("terminal_palette_manager_controller.magenta"), L10n.text("common.cyan"), L10n.text("terminal_palette_manager_controller.white")]
        ansiEditors = (0..<16).map { index in
            let editor = ColorValueEditor(draft.ansi[index])
            editor.onChange = { [weak self] value in
                guard let self else { return }; self.draft.ansi[index] = value; self.updatePreview()
            }
            return editor
        }
        let ansi = NSGridView(views: (0..<8).map { [label(colorNames[$0]), ansiEditors[$0], label(L10n.text("terminal_palette_manager_controller.bright") + colorNames[$0]), ansiEditors[$0 + 8]] })
        ansi.columnSpacing = 14; ansi.rowSpacing = 6
        ansi.rowAlignment = .none; ansi.xPlacement = .leading; ansi.yPlacement = .center
        // Grid cells only impose containment inequalities. Explicit dimensions
        // keep composite color wells from acquiring arbitrary inter-column slack.
        for grid in [roles, ansi] {
            for index in 0..<grid.numberOfColumns { grid.column(at: index).width = index.isMultiple(of: 2) ? 64 : 124 }
            for index in 0..<grid.numberOfRows { grid.row(at: index).height = 24 }
            grid.widthAnchor.constraint(equalToConstant: 418).isActive = true
            grid.heightAnchor.constraint(equalToConstant: CGFloat(grid.numberOfRows) * 24 + CGFloat(grid.numberOfRows - 1) * grid.rowSpacing).isActive = true
        }
        let right = NSStackView(views: [nameRow, hint, roles, ansiHeading, ansi])
        right.orientation = .vertical; right.alignment = .leading; right.spacing = 12
        let body = NSStackView(views: [left, right]); body.spacing = 22; body.alignment = .top
        body.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(body)
        let cancel = ActionButton(L10n.text("terminal_palette_manager_controller.revert_changes")) { [weak self] in self?.cancelChanges() }
        saveButton = ActionButton(L10n.text("terminal_palette_manager_controller.save_scheme")) { [weak self] in _ = self?.saveDraft() }
        let use = ActionButton(L10n.text("terminal_palette_manager_controller.set_as_global_default")) { [weak self] in self?.applySelected() }
        let close = ActionButton(L10n.text("common.close")) { [weak self] in self?.window?.performClose(nil) }; close.keyEquivalent = "\u{1b}"
        let actions = NSStackView(views: [cancel, saveButton, use, close]); actions.spacing = 10
        actions.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(actions)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            preview.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            preview.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18), preview.heightAnchor.constraint(equalToConstant: 174),
            body.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 18), body.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            body.trailingAnchor.constraint(lessThanOrEqualTo: preview.trailingAnchor),
            actions.trailingAnchor.constraint(equalTo: preview.trailingAnchor), actions.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            actions.topAnchor.constraint(greaterThanOrEqualTo: body.bottomAnchor, constant: 16)
        ])
    }
    func present() {
        if window?.isVisible != true { load(settings.resolved()) }
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
    }
    private func load(_ palette: TerminalPalette, isNew: Bool = false) {
        loading = true
        draft = palette; original = isNew ? nil : palette
        entries = settings.palettes
        if !entries.contains(where: { $0.id == palette.id }) { entries.append(palette) }
        table.reloadData()
        if let index = entries.firstIndex(where: { $0.id == palette.id }) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        nameField.stringValue = palette.displayName; nameField.isEditable = !palette.isBuiltIn
        for (index, editor) in roleEditors.enumerated() { editor.display(palette[keyPath: Self.roles[index].1]); editor.isEnabled = !palette.isBuiltIn }
        for (index, editor) in ansiEditors.enumerated() { editor.display(palette.ansi[index]); editor.isEnabled = !palette.isBuiltIn }
        hint.stringValue = palette.isBuiltIn ? L10n.text("terminal_palette_manager_controller.built_in_scheme_click_duplicate_to_edit_a_copy") : L10n.text("terminal_palette_manager_controller.changes_apply_to_the_preview_saving_updates_terminals_that")
        saveButton.isEnabled = !palette.isBuiltIn; deleteButton.isEnabled = !palette.isBuiltIn && !isNew
        loading = false; updatePreview()
    }
    private func updatePreview() { TerminalPaletteAppearance.apply(draft, to: preview) }
    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        return label(entries[row].displayName)
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !loading, entries.indices.contains(table.selectedRow) else { return }
        let next = entries[table.selectedRow]
        guard next.id != draft.id else { return }
        if discardAllowed() { load(next) }
        else {
            loading = true
            if let index = entries.firstIndex(where: { $0.id == draft.id }) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
            loading = false
        }
    }
    func controlTextDidChange(_ notification: Notification) { draft.name = nameField.stringValue }
    func createPalette(copySelected: Bool) {
        guard discardAllowed() else { return }
        let source = copySelected ? draft : TerminalPalette.builtIns[0]
        load(source.copied(name: copySelected ? source.displayName + L10n.text("common.copy_2") : L10n.text("terminal_palette_manager_controller.custom_color_scheme")), isNew: true)
        window?.makeFirstResponder(nameField); nameField.selectText(nil)
    }
    func cancelChanges() { load(original ?? settings.resolved()) }
    @discardableResult
    func saveDraft() -> Bool {
        guard !draft.isBuiltIn else { return true }
        guard roleEditors.allSatisfy(\.isValid), ansiEditors.allSatisfy(\.isValid) else {
            message(L10n.text("common.invalid_color_format"), L10n.text("session_window_controller.enter_a_six_digit_hexadecimal_color_such_as_d9d9d9")); return false
        }
        draft.name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        do { try draft.validate() }
        catch { message(L10n.text("terminal_palette_manager_controller.color_scheme_not_saved"), error.localizedDescription); return false }
        guard settings.save(draft) else { return false }
        load(draft); return true
    }
    private func applySelected() {
        guard !hasUnsavedChanges || saveDraft() else { return }
        settings.apply(id: draft.id)
    }
    private func deleteSelected() {
        guard !draft.isBuiltIn else { return }
        guard !settings.isInUse(draft.id) else {
            message(L10n.text("terminal_palette_manager_controller.color_scheme_is_in_use"), L10n.text("terminal_palette_manager_controller.change_the_global_default_saved_connections_and_open_terminals")); return
        }
        guard confirm(L10n.text("terminal_palette_manager_controller.delete", "\(draft.name)"), L10n.text("terminal_palette_manager_controller.this_deletes_the_saved_custom_color_scheme"), accept: L10n.text("common.delete")), settings.delete(draft.id) else { return }
        load(settings.resolved())
    }
    private func discardAllowed() -> Bool {
        !hasUnsavedChanges || confirm(L10n.text("terminal_palette_manager_controller.discard_unsaved_color_changes"), L10n.text("terminal_palette_manager_controller.saved_schemes_and_terminals_will_remain_unchanged"), accept: L10n.text("terminal_palette_manager_controller.discard_changes"))
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { discardAllowed() }
}
