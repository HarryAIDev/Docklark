import AppKit
import SessionCore
import SwiftTerm

@MainActor
final class TerminalColorSettings: NSObject {
    static let shared = TerminalColorSettings()
    static let changed = Notification.Name("Docklark.TerminalColorsChanged")
    private let defaults: UserDefaults
    private(set) var selectedID: String
    private(set) var customPalettes: [TerminalPalette] = []
    private(set) var store: CatalogStore?
    private let menus = NSHashTable<NSMenu>.weakObjects()
    private let terminals = NSHashTable<DocklarkTerminalView>.weakObjects()
    private var manager: TerminalPaletteManagerController?
    var prefersLightFullScreenColors: Bool {
        get { defaults.bool(forKey: "Docklark.PreferLightFullScreenColors") }
        set {
            guard newValue != prefersLightFullScreenColors else { return }
            defaults.set(newValue, forKey: "Docklark.PreferLightFullScreenColors")
            broadcast()
        }
    }
    var palettes: [TerminalPalette] { TerminalPalette.builtIns + customPalettes }
    var choices: [(id: String, title: String)] {
        palettes.map { ($0.id, $0.displayName) } + [(TerminalPalette.systemID, L10n.text("common.match_appearance"))]
    }
    // Keep the old interface for callers that only distinguish black/light/system.
    var scheme: SessionCore.TerminalColorScheme {
        if selectedID == TerminalPalette.systemID { return .system }
        return resolved().isDark ? .dark : .light
    }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let old = SessionCore.TerminalColorScheme(rawValue: defaults.string(forKey: "Docklark.TerminalColorScheme") ?? "") ?? .dark
        selectedID = defaults.string(forKey: "Docklark.TerminalPaletteID") ?? TerminalPalette.legacyID(old)
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(catalogChanged(_:)), name: CatalogStore.changed, object: nil)
    }
    func configure(store: CatalogStore) { self.store = store; reloadPalettes() }
    @objc private func catalogChanged(_ notification: Notification) {
        guard let source = notification.object as? CatalogStore, source === store else { return }
        reloadPalettes()
    }
    private func reloadPalettes() {
        let next = store?.value.terminalPalettes ?? []
        guard next != customPalettes else { return }
        customPalettes = next; broadcast()
    }
    func register(_ terminal: DocklarkTerminalView) { terminals.add(terminal) }
    func unregister(_ terminal: DocklarkTerminalView) { terminals.remove(terminal) }
    func resolved(id: String? = nil, legacy: SessionCore.TerminalColorScheme? = nil, darkInterface: Bool = true) -> TerminalPalette {
        TerminalPalette.resolve(id: id, legacy: legacy, globalID: selectedID, custom: customPalettes, darkInterface: darkInterface)
    }
    func apply(_ scheme: SessionCore.TerminalColorScheme) {
        defaults.set(scheme.rawValue, forKey: "Docklark.TerminalColorScheme")
        apply(id: TerminalPalette.legacyID(scheme))
    }
    func apply(id: String) {
        guard choices.contains(where: { $0.id == id }) else { return }
        selectedID = id; defaults.set(id, forKey: "Docklark.TerminalPaletteID"); broadcast()
    }
    func isInUse(_ id: String) -> Bool {
        selectedID == id || store?.value.connections.contains(where: { $0.terminalPaletteID == id }) == true ||
            terminals.allObjects.contains { $0.paletteIDOverride == id || $0.appliedPalette?.id == id }
    }
    @discardableResult
    func save(_ palette: TerminalPalette) -> Bool {
        guard let store, !palette.isBuiltIn else { return false }
        return store.modify { catalog in
            if let index = catalog.terminalPalettes.firstIndex(where: { $0.id == palette.id }) { catalog.terminalPalettes[index] = palette }
            else { catalog.terminalPalettes.append(palette) }
        }
    }
    @discardableResult
    func delete(_ id: String) -> Bool {
        guard let store, customPalettes.contains(where: { $0.id == id }), !isInUse(id) else { return false }
        return store.modify { $0.terminalPalettes.removeAll { $0.id == id } }
    }
    private func broadcast() {
        for menu in menus.allObjects { populate(menu) }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    func makeMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.text("common.terminal_color_scheme")); menu.autoenablesItems = false
        menus.add(menu); populate(menu); return menu
    }
    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        for choice in choices {
            let item = NSMenuItem(title: choice.title, action: #selector(selectScheme(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = choice.id
            item.state = selectedID == choice.id ? .on : .off; menu.addItem(item)
        }
        menu.addItem(.separator())
        let fullScreen = NSMenuItem(title: L10n.text("terminal_color_settings.light_full_screen"),
            action: #selector(toggleFullScreenColors), keyEquivalent: "")
        fullScreen.target = self
        fullScreen.state = prefersLightFullScreenColors ? .on : .off
        fullScreen.toolTip = L10n.text("terminal_color_settings.light_full_screen_help")
        menu.addItem(fullScreen)
        let manage = NSMenuItem(title: L10n.text("terminal_color_settings.manage_color_schemes"), action: #selector(showManager), keyEquivalent: "")
        manage.target = self; manage.isEnabled = store != nil; menu.addItem(manage)
    }
    @objc private func selectScheme(_ item: NSMenuItem) { if let id = item.representedObject as? String { apply(id: id) } }
    @objc private func toggleFullScreenColors() { prefersLightFullScreenColors.toggle() }
    @objc func showManager() {
        guard store != nil else { return }
        if manager == nil { manager = TerminalPaletteManagerController(settings: self) }
        manager?.present()
    }
}

@MainActor
enum TerminalPaletteAppearance {
    static func apply(_ palette: TerminalPalette, to terminal: TerminalView) {
        terminal.ansi256PaletteStrategy = palette.standard256Colors ? .xterm : .base16Lab
        terminal.nativeForegroundColor = SearchColorSettings.color(palette.foreground)
        terminal.nativeBackgroundColor = SearchColorSettings.color(palette.background)
        terminal.installColors(palette.ansi.map {
            Color(red: UInt16(($0 >> 16) & 255) * 257, green: UInt16(($0 >> 8) & 255) * 257, blue: UInt16($0 & 255) * 257)
        })
        terminal.caretColor = SearchColorSettings.color(palette.cursor)
        terminal.caretTextColor = SearchColorSettings.color(palette.cursorText)
        terminal.selectedTextForegroundColor = SearchColorSettings.color(palette.selectionForeground)
        terminal.selectedTextBackgroundColor = SearchColorSettings.color(palette.selectionBackground)
        terminal.updateColorScheme(palette.isDark ? .dark : .light)
    }
    static func sameColors(_ a: TerminalPalette, _ b: TerminalPalette) -> Bool {
        var normalized = a; normalized.id = b.id; normalized.name = b.name
        return normalized == b
    }
}
