import AppKit
import SessionCore
import SwiftTerm

@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    let coordinator: OnboardingCoordinator
    let heading = label("")
    let subtitle = label("")
    let progress = label("")
    let preview = PalettePreviewTerminal(frame: .zero)
    let paletteTable = NSTableView()
    let nameField = NSTextField()
    private(set) var cards: [OnboardingCard] = []
    private(set) var colorEditors: [OnboardingColorEditor] = []
    private(set) var advancedExpanded = false
    private(set) var nextButton: NSButton!
    private(set) var backButton: NSButton!
    var onQuit: () -> Void = { NSApp.terminate(nil) }
    private let root = OnboardingSurface(frame: NSRect(x: 0, y: 0, width: 760, height: 560))
    private let body = OnboardingSurface(frame: NSRect(x: 28, y: 140, width: 704, height: 328))
    private let logo = NSImageView()
    private let summary = label("", small: true)
    private let notice = NSTextField(wrappingLabelWithString: "")
    private var choices: [(String, String, TerminalPalette)] = []
    private var rendering = false
    private var preservingEditor = false
    private var invalidName = false
    private var customNameInput: String?
    private var customColorInputs: [String: String] = [:]
    private var invalidColors = Set<String>()
    private let installsMenu: Bool
    private let generatesThumbnails: Bool
    private var thumbnailTask: Task<Void, Never>?
    private var thumbnails: [AppearanceSettings.Mode: NSImage] = [:]
    private var localizer: Localizer { coordinator.draft.localizer }
    private var dark: Bool { root.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private var isCustom: Bool { coordinator.draft.customPalette?.id == coordinator.draft.paletteID }
    private static let roles: [(String, WritableKeyPath<TerminalPalette, UInt32>)] = [
        ("terminal_palette_manager_controller.default_text", \.foreground),
        ("terminal_palette_manager_controller.terminal_background", \.background),
        ("terminal_palette_manager_controller.cursor", \.cursor),
        ("terminal_palette_manager_controller.cursor_text", \.cursorText),
        ("terminal_palette_manager_controller.selected_text", \.selectionForeground),
        ("terminal_palette_manager_controller.selection_background", \.selectionBackground)
    ]

    init(coordinator: OnboardingCoordinator, installsMenu: Bool = true, generatesThumbnails: Bool = true) {
        self.coordinator = coordinator; self.installsMenu = installsMenu; self.generatesThumbnails = generatesThumbnails
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Docklark"; window.isReleasedWhenClosed = false; window.tabbingMode = .disallowed
        window.contentView = root; window.delegate = self; window.center()
        logo.frame = NSRect(x: 24, y: 19, width: 60, height: 60); logo.imageScaling = .scaleProportionallyDown
        heading.frame = NSRect(x: 96, y: 24, width: 636, height: 32); heading.font = .systemFont(ofSize: 24, weight: .semibold)
        subtitle.frame = NSRect(x: 96, y: 63, width: 636, height: 22); subtitle.font = .systemFont(ofSize: 12); subtitle.textColor = .secondaryLabelColor
        progress.frame = NSRect(x: 28, y: 106, width: 704, height: 24); progress.font = .systemFont(ofSize: 12, weight: .medium)
        let line = NSBox(frame: NSRect(x: 28, y: 480, width: 704, height: 1)); line.boxType = .separator
        summary.frame = NSRect(x: 28, y: 487, width: 704, height: 18); summary.textColor = .secondaryLabelColor
        notice.frame = NSRect(x: 28, y: 510, width: 460, height: 42); notice.font = .systemFont(ofSize: 11)
        backButton = ActionButton("") { [weak self] in self?.goBack() }
        backButton.frame = NSRect(x: 496, y: 514, width: 100, height: 30)
        nextButton = ActionButton("") { [weak self] in self?.advance() }
        nextButton.frame = NSRect(x: 604, y: 514, width: 128, height: 30); nextButton.keyEquivalent = "\r"
        for view in [logo, heading, subtitle, progress, body, line, summary, notice, backButton!, nextButton!] { root.addSubview(view) }
        preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        preview.suspendsRenderingWhenNotVisible = false
        preview.setAccessibilityLabel(localizer.text("onboarding.terminal"))
        root.onAppearanceChange = { [weak self] in self?.refreshAppearance() }
        coordinator.onChange = { [weak self] in
            guard let self else { return }
            if self.preservingEditor { self.updatePreview(); self.updateFooter() }
            else { self.render() }
        }
        render()
    }
    required init?(coder: NSCoder) { fatalError("Use init(coordinator:)") }
    func present() {
        showWindow(nil)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func dismissAfterCompletion() {
        thumbnailTask?.cancel(); thumbnailTask = nil
        coordinator.onChange = nil; window?.delegate = nil; close()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { onQuit(); return false }
    private func render() {
        guard !rendering else { return }; rendering = true
        defer { rendering = false }
        let keepsPreview = coordinator.draft.step == .terminal && !coordinator.settingsSaved
        body.subviews.filter { !keepsPreview || $0 !== preview }.forEach { $0.removeFromSuperview() }
        cards = []; colorEditors = []
        let step = coordinator.draft.step
        let titles = ["welcome", "choose_appearance", "choose_terminal"]
        let details = ["welcome_detail", "appearance_detail", "terminal_detail"]
        heading.stringValue = localizer.text("onboarding." + titles[step.rawValue])
        subtitle.stringValue = localizer.text("onboarding." + details[step.rawValue])
        let steps = ["language", "appearance", "terminal"].enumerated().map { index, name in
            "\(index < step.rawValue ? "✓" : String(index + 1))  \(localizer.text("onboarding." + name))"
        }
        progress.stringValue = steps.joined(separator: "     ›     ")
        if coordinator.settingsSaved {
            let text = NSTextField(wrappingLabelWithString: localizer.text(coordinator.restartFailed ? "onboarding.restart_failed" : "onboarding.restarting"))
            text.font = .systemFont(ofSize: 17); text.alignment = .center
            text.frame = NSRect(x: 90, y: 100, width: 524, height: 110); body.addSubview(text)
        } else {
            switch step { case .language: buildLanguage(); case .appearance: buildAppearance(); case .terminal: buildTerminal() }
        }
        refreshAppearance(); updateFooter()
        if installsMenu { installMenu() }
    }
    func selectLanguage(_ language: AppLanguage) { coordinator.update { $0.language = language } }
    private func buildLanguage() {
        for (index, language) in AppLanguage.allCases.enumerated() {
            let card = OnboardingCard(title: language.nativeName, detail: localizer.text(language == .english ? "onboarding.english_detail" : "onboarding.chinese_detail"),
                frame: NSRect(x: 72 + index * 286, y: 55, width: 270, height: 190))
            card.chosen = coordinator.draft.language == language
            card.onChoose = { [weak self] in self?.selectLanguage(language); self?.focusCard(index) }
            card.onArrow = { [weak self] delta in
                let next = (index + delta + 2) % 2; self?.selectLanguage(AppLanguage.allCases[next]); self?.focusCard(next)
            }
            cards.append(card); body.addSubview(card)
        }
        addLaterHint()
    }
    private func focusCard(_ index: Int) { if cards.indices.contains(index) { window?.makeFirstResponder(cards[index]) } }
    private func buildAppearance() {
        let modes: [AppearanceSettings.Mode] = [.light, .system, .dark]
        for (index, mode) in modes.enumerated() {
            let card = OnboardingCard(title: localizer.text("onboarding." + mode.rawValue), detail: localizer.text("onboarding." + mode.rawValue + "_detail"),
                frame: NSRect(x: index * 240, y: 24, width: 224, height: 240))
            card.thumbnail = thumbnails[mode]
            card.chosen = coordinator.draft.appearanceMode == mode.rawValue
            card.onChoose = { [weak self] in self?.coordinator.selectAppearance(mode); self?.focusCard(index) }
            card.onArrow = { [weak self] delta in
                let next = (index + delta + 3) % 3; self?.coordinator.selectAppearance(modes[next]); self?.focusCard(next)
            }
            cards.append(card); body.addSubview(card)
        }
        addLaterHint()
        if generatesThumbnails, thumbnails.isEmpty, thumbnailTask == nil {
            thumbnailTask = Task { [weak self] in
                let images = await OnboardingThumbnailRenderer.render()
                guard !Task.isCancelled, let self else { return }
                self.thumbnails = images
                if self.coordinator.draft.step == .appearance, self.cards.count == 3 {
                    for (index, mode) in modes.enumerated() { self.cards[index].thumbnail = images[mode] }
                }
            }
        }
    }
    private func addLaterHint() {
        let hint = label(localizer.text("onboarding.later"), small: true); hint.alignment = .center
        hint.textColor = .secondaryLabelColor; hint.frame = NSRect(x: 0, y: 294, width: 704, height: 22); body.addSubview(hint)
    }
    private func buildTerminal() {
        choices = TerminalPalette.builtIns.map { ($0.id, $0.displayName(using: localizer), $0) }
        choices.append((TerminalPalette.systemID, localizer.text("common.match_appearance"), TerminalPalette.resolve(id: TerminalPalette.systemID, darkInterface: dark)))
        if let custom = coordinator.draft.customPalette { choices.append((custom.id, custom.name, custom)) }
        if paletteTable.tableColumns.isEmpty {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("palette")); column.width = 172
            paletteTable.addTableColumn(column); paletteTable.headerView = nil
            paletteTable.rowHeight = 39; paletteTable.intercellSpacing = NSSize(width: 0, height: 2)
            paletteTable.dataSource = self; paletteTable.delegate = self; paletteTable.allowsEmptySelection = false
            paletteTable.style = .plain
        }
        paletteTable.setAccessibilityLabel(localizer.text("onboarding.terminal"))
        let list = NSScrollView(frame: NSRect(x: 0, y: 0, width: 190, height: 286))
        list.documentView = paletteTable; list.hasVerticalScroller = true; list.autohidesScrollers = true; list.borderType = .bezelBorder
        body.addSubview(list); reloadPaletteRows()
        paletteTable.scrollRowToVisible(paletteTable.selectedRow)
        let customize = ActionButton(localizer.text("onboarding.customize")) { [weak self] in self?.createCustomPalette() }
        customize.frame = NSRect(x: 0, y: 297, width: 190, height: 28); body.addSubview(customize)
        preview.frame = NSRect(x: 208, y: 0, width: 496, height: 136)
        if preview.superview !== body { body.addSubview(preview) }
        if isCustom { buildEditor() }
        else {
            let hint = NSTextField(wrappingLabelWithString: localizer.text("onboarding.builtin_hint"))
            hint.font = .systemFont(ofSize: 12); hint.textColor = .secondaryLabelColor
            hint.frame = NSRect(x: 222, y: 182, width: 468, height: 100); body.addSubview(hint)
        }
        updatePreview()
    }
    func createCustomPalette() { coordinator.customize(dark: dark); window?.makeFirstResponder(nameField) }
    func toggleAdvanced() { advancedExpanded.toggle(); render() }
    private func buildEditor() {
        guard let custom = coordinator.draft.customPalette else { return }
        let scroll = NSScrollView(frame: NSRect(x: 208, y: 148, width: 496, height: 180))
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        let document = OnboardingSurface(frame: NSRect(x: 0, y: 0, width: 478, height: advancedExpanded ? 528 : 178))
        scroll.documentView = document; body.addSubview(scroll)
        let name = label(localizer.text("onboarding.scheme_name")); name.frame = NSRect(x: 0, y: 0, width: 48, height: 24)
        nameField.frame = NSRect(x: 54, y: 0, width: 408, height: 24); nameField.stringValue = customNameInput ?? custom.name; nameField.delegate = self
        nameField.textColor = invalidName ? .systemRed : .labelColor
        nameField.setAccessibilityLabel(name.stringValue); document.addSubview(name); document.addSubview(nameField)
        let expand = NSButton(title: (advancedExpanded ? "▾ " : "▸ ") + localizer.text("onboarding.advanced"), target: self, action: #selector(expandAdvanced))
        expand.isBordered = false; expand.alignment = .left; expand.font = .systemFont(ofSize: 11, weight: .medium)
        expand.frame = NSRect(x: 0, y: 27, width: 462, height: 22); document.addSubview(expand)
        for (index, role) in Self.roles.enumerated() {
            addColor(title: localizer.text(role.0), value: custom[keyPath: role.1], index: index, top: 50, to: document) { palette, rgb in palette[keyPath: role.1] = rgb }
        }
        if advancedExpanded {
            for index in 0..<16 {
                let title = localizer.text(index < 8 ? "onboarding.normal" : "onboarding.bright") + " \(index % 8)"
                addColor(title: title, value: custom.ansi[index], index: index, top: 188, to: document) { palette, rgb in palette.ansi[index] = rgb }
            }
        }
    }
    @objc private func expandAdvanced() { toggleAdvanced() }
    private func addColor(title: String, value: UInt32, index: Int, top: Int, to document: NSView,
                          change: @escaping (inout TerminalPalette, UInt32) -> Void) {
        let x = CGFloat(index % 2 * 238), y = CGFloat(top + index / 2 * 42)
        let name = label(title, small: true); name.frame = NSRect(x: x, y: y, width: 224, height: 16); document.addSubview(name)
        let editor = OnboardingColorEditor(value: value, role: title, localizer: localizer)
        let inputKey = "\(top).\(index)"
        if let input = customColorInputs[inputKey] {
            editor.hex.stringValue = input; editor.hex.textColor = RGBColor.parse(input) == nil ? .systemRed : .labelColor
        }
        editor.frame.origin = NSPoint(x: x, y: y + 17); document.addSubview(editor); colorEditors.append(editor)
        editor.onChange = { [weak self, weak editor] rgb, valid in
            guard let self, let editor else { return }
            self.customColorInputs[inputKey] = editor.hex.stringValue
            if valid { self.invalidColors.remove(inputKey) } else { self.invalidColors.insert(inputKey) }
            if valid, let rgb {
                self.preservingEditor = true
                self.coordinator.update { if $0.customPalette != nil { change(&$0.customPalette!, rgb) } }
                self.preservingEditor = false
            }
            self.updateFooter()
        }
    }
    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === nameField, var custom = coordinator.draft.customPalette else { return }
        custom.name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        customNameInput = nameField.stringValue
        invalidName = (try? custom.validate(using: localizer)) == nil
        nameField.textColor = invalidName ? .systemRed : .labelColor
        if !invalidName {
            preservingEditor = true; coordinator.update { $0.customPalette = custom }; preservingEditor = false
            if let index = choices.firstIndex(where: { $0.0 == custom.id }) {
                choices[index] = (custom.id, custom.name, custom); reloadPaletteRows()
            }
        }
        updateFooter()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { choices.count }
    private func reloadPaletteRows() {
        let wasRendering = rendering; rendering = true
        defer { rendering = wasRendering }
        paletteTable.reloadData()
        if let row = choices.firstIndex(where: { $0.0 == coordinator.draft.paletteID }) {
            paletteTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard choices.indices.contains(row) else { return nil }
        let choice = choices[row], cell = NSView(frame: NSRect(x: 0, y: 0, width: 170, height: 39))
        let title = label(choice.1, small: true); title.frame = NSRect(x: 8, y: 19, width: 158, height: 18); cell.addSubview(title)
        for (index, rgb) in [choice.2.background, choice.2.foreground, choice.2.ansi[2], choice.2.ansi[4], choice.2.ansi[6]].enumerated() {
            let dot = NSView(frame: NSRect(x: 9 + index * 15, y: 6, width: 11, height: 7)); dot.wantsLayer = true
            dot.layer?.backgroundColor = SearchColorSettings.color(rgb).cgColor; dot.layer?.cornerRadius = 2
            cell.addSubview(dot)
        }
        cell.setAccessibilityElement(true); cell.setAccessibilityLabel(choice.1)
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !rendering, choices.indices.contains(paletteTable.selectedRow) else { return }
        let id = choices[paletteTable.selectedRow].0
        guard id != coordinator.draft.paletteID else { return }
        coordinator.update { $0.paletteID = id }; window?.makeFirstResponder(paletteTable)
    }
    private func refreshAppearance() {
        logo.image = BrandArtwork.image(dark: dark, pixels: 128)
        progress.textColor = OnboardingCard.accent(dark: dark)
        cards.forEach { $0.needsDisplay = true }
        if coordinator.draft.step == .terminal {
            if let index = choices.firstIndex(where: { $0.0 == TerminalPalette.systemID }) {
                choices[index].2 = TerminalPalette.resolve(id: TerminalPalette.systemID, darkInterface: dark)
                reloadPaletteRows()
            }
            updatePreview()
        }
    }
    private func updatePreview() {
        guard coordinator.draft.step == .terminal else { return }
        let palette = coordinator.draft.palette(dark: dark)
        if isCustom, let index = choices.firstIndex(where: { $0.0 == palette.id }), choices[index].2 != palette {
            choices[index].2 = palette; reloadPaletteRows()
        }
        TerminalPaletteAppearance.apply(palette, to: preview)
        preview.feed(text: "\u{1b}[2J\u{1b}[H" + PalettePreviewTerminal.onboardingSample(using: localizer, palette: palette))
        preview.needsDisplay = true
    }
    private func updateFooter() {
        let draft = coordinator.draft
        summary.stringValue = draft.language.nativeName + "  ·  " + localizer.text("onboarding." + draft.appearanceMode) + "  ·  " + draft.paletteName(using: localizer)
        backButton.title = localizer.text(coordinator.settingsSaved ? "onboarding.quit" : "onboarding.back")
        backButton.isHidden = draft.step == .language && !coordinator.settingsSaved
        backButton.isEnabled = !coordinator.isFinishing
        let validatesCustom = draft.step == .terminal && isCustom
        let invalidColors = validatesCustom && (!self.invalidColors.isEmpty || colorEditors.contains { !$0.isValid })
        let invalid = validatesCustom && invalidName || invalidColors
        var text = coordinator.errorMessage ?? (validatesCustom && invalidName ? localizer.text("onboarding.invalid_name") : invalidColors ? localizer.text("onboarding.invalid_color") : "")
        if text.isEmpty, draft.step == .terminal, coordinator.requiresRestart { text = localizer.text("onboarding.restart_note") }
        notice.stringValue = text; notice.textColor = invalid || coordinator.errorMessage != nil ? .systemRed : .secondaryLabelColor
        let key = coordinator.restartFailed ? "retry_restart" : coordinator.isFinishing ? "saving" : draft.step != .terminal ? "continue" : coordinator.requiresRestart ? "finish_restart" : "start"
        nextButton.title = localizer.text("onboarding." + key)
        nextButton.isEnabled = !invalid && !coordinator.isFinishing
    }
    func advance() {
        guard nextButton.isEnabled else { return }
        if coordinator.restartFailed { coordinator.retryRestart(); return }
        switch coordinator.draft.step {
        case .language: coordinator.move(to: .appearance)
        case .appearance: coordinator.move(to: .terminal)
        case .terminal: coordinator.finish()
        }
    }
    private func goBack() {
        if coordinator.settingsSaved { onQuit(); return }
        if let step = OnboardingStep(rawValue: coordinator.draft.step.rawValue - 1) { coordinator.move(to: step) }
    }
    private func installMenu() {
        let menu = NSMenu(), item = NSMenuItem(), app = NSMenu()
        item.submenu = app; menu.addItem(item)
        let quit = ActionMenuItem(localizer.text("onboarding.quit")) { [weak self] in self?.onQuit() }
        quit.keyEquivalent = "q"; app.addItem(quit)
        let editItem = NSMenuItem(title: localizer.text("onboarding.edit"), action: nil, keyEquivalent: "")
        let edit = NSMenu(title: editItem.title); editItem.submenu = edit; menu.addItem(editItem)
        for (key, action, shortcut) in [("cut", #selector(NSText.cut(_:)), "x"), ("copy", #selector(NSText.copy(_:)), "c"),
                                      ("paste", #selector(NSText.paste(_:)), "v"), ("select_all", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: localizer.text("onboarding." + key), action: action, keyEquivalent: shortcut)
        }
        NSApp.mainMenu = menu
    }
}
