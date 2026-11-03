import AppKit
import SessionCore
import UniformTypeIdentifiers

@MainActor
final class ThemeCardButton: ToolHoverButton {
    let palette: TerminalPalette
    init(_ palette: TerminalPalette, action: @escaping () -> Void) {
        self.palette = palette
        super.init(frame: .zero)
        title = palette.displayName
        isBordered = false
        target = self
        self.action = #selector(invoke)
        handler = action
        setAccessibilityLabel(title)
        heightAnchor.constraint(equalToConstant: 94).isActive = true
    }
    private var handler: (() -> Void)?
    required init?(coder: NSCoder) { fatalError("Use init(palette:action:)") }
    @objc private func invoke() { handler?() }
    override func draw(_ dirtyRect: NSRect) {
        SearchColorSettings.color(palette.background).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        ToolButtonAppearance.drawHover(on: self, hovered: hoverFeedback.isHovered)
        (title as NSString).draw(
            at: NSPoint(x: 12, y: 10),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: SearchColorSettings.color(palette.foreground),
            ])
        for (index, text) in ["demo@docklark ~ $", "INFO 服务正常  WARN  ERROR", "中文 / Selection / ANSI"].enumerated() {
            (text as NSString).draw(
                at: NSPoint(x: 12, y: 30 + CGFloat(index) * 15),
                withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
                    .foregroundColor: SearchColorSettings.color(index == 1 ? palette.ansi[2] : palette.foreground),
                ])
        }
        for index in 0..<16 {
            SearchColorSettings.color(palette.ansi[index]).setFill()
            NSRect(
                x: 12 + CGFloat(index) * max(5, (bounds.width - 24) / 16), y: bounds.height - 10,
                width: max(5, (bounds.width - 24) / 16), height: 6
            ).fill()
        }
        if state == .on {
            NSColor.controlAccentColor.setStroke()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 7, yRadius: 7)
            path.lineWidth = 2
            path.stroke()
        }
    }
}

@MainActor
final class ThemeCenterController: NSViewController, NSSearchFieldDelegate {
    let colors: TerminalColorSettings
    var sessionProvider: () -> SSHSession?
    private let search = NSSearchField()
    private let filter = ToolPopUpButton()
    private let scope = ToolPopUpButton()
    private let fontScope = ToolPopUpButton()
    private let typography: TerminalTypographySettings
    private var fontButton: NSButton?
    private let followInterface = ToolHoverButton(
        checkboxWithTitle: toolText("终端跟随界面", "Match interface"), target: nil, action: nil)
    private let fullScreenColors = ToolHoverButton(
        checkboxWithTitle: L10n.text("terminal_color_settings.light_full_screen"), target: nil, action: nil)
    private let cards = ToolDocumentStack()
    private let preview = PalettePreviewTerminal(frame: NSRect(x: 0, y: 0, width: 650, height: 130))
    private var selected: TerminalPalette
    private var favorites: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "Docklark.FavoriteThemes") ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "Docklark.FavoriteThemes") }
    }
    init(colors: TerminalColorSettings, typography: TerminalTypographySettings = .shared, sessionProvider: @escaping () -> SSHSession?) {
        self.colors = colors
        self.typography = typography
        self.sessionProvider = sessionProvider
        selected = sessionProvider()?.terminal.appliedPalette ?? colors.resolved()
        super.init(nibName: nil, bundle: nil)
        let terminal = sessionProvider()?.terminal
        if (terminal?.temporaryPaletteID ?? terminal?.paletteIDOverride ?? terminal?.colorSchemeOverride.map(
            TerminalPalette.legacyID) ?? colors.selectedID) == TerminalPalette.systemID
        {
            selected.id = TerminalPalette.systemID
            selected.name = toolText("跟随界面", "Match interface")
        }
        view = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 620))
        search.placeholderString = toolText("搜索主题", "Search themes")
        search.delegate = self
        filter.addItems(withTitles: [
            toolText("全部", "All"), toolText("深色", "Dark"), toolText("浅色", "Light"), toolText("收藏", "Favorites"),
        ])
        filter.target = self
        filter.action = #selector(reload)
        scope.addItems(withTitles: [
            toolText("当前会话临时应用", "Apply to this session"), toolText("保存为连接默认", "Save as connection default"),
            toolText("设为全局默认", "Set global default"),
        ])
        let apply = ToolActionButton(toolText("应用主题", "Apply theme")) { [weak self] in self?.apply() }
        let favorite = ToolActionButton("★") { [weak self] in
            guard let self else { return }
            var set = self.favorites
            if !set.insert(self.selected.id).inserted { set.remove(self.selected.id) }
            self.favorites = set
            self.reload()
        }
        favorite.setAccessibilityLabel(toolText("收藏／取消收藏主题", "Toggle theme favorite"))
        let imports = ToolActionButton(toolText("导入…", "Import…")) { [weak self] in self?.importPalette() }
        let exports = ToolActionButton(toolText("导出…", "Export…")) { [weak self] in self?.exportPalette() }
        let edit = ToolActionButton(toolText("高级编辑…", "Advanced editor…")) { [weak colors] in colors?.showManager() }
        fontScope.addItems(withTitles: [
            toolText("字体：当前会话", "Font: This session"), toolText("字体：全局默认", "Font: Global default"),
        ])
        fontScope.target = self
        fontScope.action = #selector(updateFontControls)
        followInterface.target = self
        followInterface.action = #selector(followAppearance)
        fullScreenColors.target = self
        fullScreenColors.action = #selector(changeFullScreenColors)
        fullScreenColors.toolTip = L10n.text("terminal_color_settings.light_full_screen_help")
        let typography = ToolActionButton(toolText("字体…", "Font…")) { [weak self] in self?.chooseFont() }
        fontButton = typography
        let background = ToolActionButton(toolText("透明与模糊…", "Transparency and blur…")) {
            WindowOpacitySettings.shared.showSettings()
        }
        let appearance = ToolPopUpButton()
        appearance.addItems(withTitles: [
            toolText("界面：跟随系统", "Interface: System"), toolText("界面：深色", "Interface: Dark"),
            toolText("界面：浅色", "Interface: Light"),
        ])
        appearance.target = self
        appearance.action = #selector(changeAppearance(_:))
        appearance.selectItem(
            at: ["system", "dark", "light"].firstIndex(
                of: UserDefaults.standard.string(forKey: "Docklark.Appearance") ?? "system") ?? 0)
        preview.feed(text: PalettePreviewTerminal.sample)
        preview.heightAnchor.constraint(equalToConstant: 130).isActive = true
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = cards
        cards.orientation = .vertical
        cards.alignment = .leading
        cards.spacing = 8
        cards.translatesAutoresizingMaskIntoConstraints = false
        cards.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        let header = NSStackView(views: [search, filter, favorite, imports, exports, edit])
        header.spacing = 6
        let actions = NSStackView(views: [scope, apply])
        actions.spacing = 6
        let options = NSStackView(views: [followInterface, fontScope, typography, background, appearance])
        options.spacing = 6
        let root = NSStackView(views: [header, preview, actions, options, fullScreenColors, scroll])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        pin(root, to: view, inset: 14)
        for child in [header, preview, actions, options, scroll] {
            child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(reload), name: TerminalColorSettings.changed, object: nil)
        reload()
    }
    required init?(coder: NSCoder) { fatalError("Use init(colors:sessionProvider:)") }
    func controlTextDidChange(_ obj: Notification) { reload() }
    @objc func reload() {
        updateFontControls()
        fullScreenColors.state = colors.prefersLightFullScreenColors ? .on : .off
        followInterface.state = selected.id == TerminalPalette.systemID ? .on : .off
        cards.arrangedSubviews.forEach {
            cards.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let matches = colors.palettes.filter { palette in
            (search.stringValue.isEmpty || palette.displayName.localizedCaseInsensitiveContains(search.stringValue))
                && (filter.indexOfSelectedItem != 1 || palette.isDark)
                && (filter.indexOfSelectedItem != 2 || !palette.isDark)
                && (filter.indexOfSelectedItem != 3 || favorites.contains(palette.id))
        }
        for offset in stride(from: 0, to: matches.count, by: 2) {
            let row = NSStackView()
            row.distribution = .fillEqually
            row.spacing = 8
            for palette in matches[offset..<min(offset + 2, matches.count)] {
                let card = ThemeCardButton(palette) { [weak self] in
                    self?.selected = palette
                    self?.reload()
                }
                card.state = palette.id == selected.id ? .on : .off
                row.addArrangedSubview(card)
            }
            if row.arrangedSubviews.count == 1 { row.addArrangedSubview(NSView()) }
            cards.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: cards.widthAnchor).isActive = true
        }
        if matches.isEmpty { cards.addArrangedSubview(label(toolText("没有匹配的主题", "No matching themes"))) }
        TerminalPaletteAppearance.apply(selected, to: preview)
    }
    @objc private func changeFullScreenColors() {
        colors.prefersLightFullScreenColors = fullScreenColors.state == .on
    }
    @objc private func followAppearance() {
        if followInterface.state == .on {
            selected = colors.resolved(
                id: TerminalPalette.systemID,
                darkInterface: view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
            selected.id = TerminalPalette.systemID
            selected.name = toolText("跟随界面", "Match interface")
        } else {
            selected = colors.resolved()
        }
        reload()
    }
    private func apply() {
        if scope.indexOfSelectedItem == 2 {
            colors.apply(id: selected.id)
            return
        }
        guard let session = sessionProvider() else {
            message(toolText("请选择会话", "Select a session"), toolText("或选择设为全局默认", "Or choose Set global default"))
            return
        }
        if scope.indexOfSelectedItem == 0 {
            session.terminal.temporaryPaletteID = selected.id
        } else if let store = colors.store {
            let id = session.profile.id
            let palette = selected.id
            if store.modify({ catalog in
                guard let index = catalog.connections.firstIndex(where: { $0.id == id }) else {
                    throw ConfigurationError(toolText("临时连接请先保存", "Save this temporary connection first"))
                }
                catalog.connections[index].terminalPaletteID = palette
            }) {
                session.terminal.temporaryPaletteID = nil
            }
        }
    }
    private func importPalette() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .propertyList, .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let bytes = try handle.read(upToCount: 1024 * 1024 + 1) ?? Data()
            let palette = try TerminalPaletteImport.read(
                bytes, name: url.deletingPathExtension().lastPathComponent,
                iterm: url.pathExtension.lowercased() == "itermcolors", converter: ImportedPaletteColorSpace.convert)
            if colors.save(palette) {
                selected = palette
                reload()
            }
        } catch { message(toolText("导入失败", "Import failed"), error.localizedDescription) }
    }
    private func exportPalette() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = selected.name + ".json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(selected).write(to: url, options: .atomic)
        } catch { message(toolText("导出失败", "Export failed"), error.localizedDescription) }
    }
    private func chooseFont() {
        guard let font = fontForCurrentScope else { return }
        let manager = NSFontManager.shared
        manager.setSelectedFont(font, isMultiple: false)
        manager.target = self
        manager.action = #selector(changeFont(_:))
        manager.orderFrontFontPanel(nil)
    }
    @objc private func changeFont(_ sender: NSFontManager) {
        guard let font = fontForCurrentScope else { return }
        _ = applyFont(sender.convert(font))
    }
    private var fontForCurrentScope: NSFont? {
        fontScope.indexOfSelectedItem == 1 ? typography.font : sessionProvider()?.terminal.font
    }
    @objc func updateFontControls() { fontButton?.isEnabled = fontForCurrentScope != nil }
    @discardableResult
    func applyFont(_ font: NSFont) -> Bool {
        guard font.isFixedPitch, (8...48).contains(font.pointSize) else { return false }
        if fontScope.indexOfSelectedItem == 1 {
            return typography.apply(font, selected: sessionProvider()?.terminal)
        } else if let session = sessionProvider() {
            session.terminal.font = font
            return true
        }
        return false
    }
    @objc private func changeAppearance(_ sender: NSPopUpButton) {
        let setting: AppearanceSettings.Mode =
            sender.indexOfSelectedItem == 1 ? .dark : sender.indexOfSelectedItem == 2 ? .light : .system
        AppearanceSettings().apply(setting)
    }
}

// iTerm's legacy calibrated RGB files use Generic RGB, not sRGB component values.
enum ImportedPaletteColorSpace {
    static func convert(_ space: String, _ red: Double, _ green: Double, _ blue: Double) throws -> (
        Double, Double, Double
    ) {
        let color: NSColor
        switch space {
        case "Calibrated": color = NSColor(calibratedRed: red, green: green, blue: blue, alpha: 1)
        case "P3", "Display P3": color = NSColor(displayP3Red: red, green: green, blue: blue, alpha: 1)
        default: throw ConfigurationError("不支持颜色空间 / Unsupported color space: " + space)
        }
        guard let srgb = color.usingColorSpace(.sRGB) else {
            throw ConfigurationError("无法转换颜色空间 / Unable to convert color space")
        }
        return (
            max(0, min(1, srgb.redComponent)), max(0, min(1, srgb.greenComponent)), max(0, min(1, srgb.blueComponent))
        )
    }
}
