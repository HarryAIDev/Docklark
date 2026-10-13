import AppKit

/// Keep the historical bundle identifier and configuration directory for in-place upgrades.
enum AppIdentity {
    static let name = "Docklark"
    static let developer = "Harry"
    static let website = URL(string: "https://docklark.com")!
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "DocklarkDisplayVersion") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "未打包开发版"
    }
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未打包" }
    static var aboutText: String { "版本：\(version)（构建 \(build)）\n开发者：\(developer)\n官方网站：\(website.host ?? "docklark.com")" }
}

@MainActor
final class AppearanceSettings: NSObject {
    enum Mode: String, CaseIterable {
        case system, light, dark
        var title: String { switch self { case .system: "跟随系统"; case .light: "浅色"; case .dark: "深色" } }
    }
    private let defaults: UserDefaults
    private(set) var mode: Mode
    private var items: [NSMenuItem] = []
    private var appearanceObservation: NSKeyValueObservation?
    private let icons: ApplicationIconProvider

    init(defaults: UserDefaults = .standard, icons: ApplicationIconProvider = ApplicationIconProvider()) {
        self.icons = icons
        self.defaults = defaults
        mode = Mode(rawValue: defaults.string(forKey: "Docklark.Appearance") ?? "") ?? .system
        super.init()
    }
    func apply(_ mode: Mode) {
        self.mode = mode; defaults.set(mode.rawValue, forKey: "Docklark.Appearance")
        switch mode {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        if appearanceObservation == nil {
            appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refreshApplicationIcon() }
            }
        }
        refreshApplicationIcon()
        // Windows/views inherit the app's appearance, including newly opened dialogs.
        for (index, item) in items.enumerated() { item.state = Mode.allCases[index] == mode ? .on : .off }
    }
    func refreshApplicationIcon() {
        if let image = icons.image(for: NSApp.effectiveAppearance) {
            NSApp.applicationIconImage = image
            NSApp.dockTile.display()
        }
    }
    func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "主题"); menu.autoenablesItems = false; items = []
        for (index, mode) in Mode.allCases.enumerated() {
            let item = NSMenuItem(title: mode.title, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.target = self; item.tag = index; item.state = self.mode == mode ? .on : .off
            items.append(item); menu.addItem(item)
        }
        return menu
    }
    @objc private func selectMode(_ item: NSMenuItem) { if Mode.allCases.indices.contains(item.tag) { apply(Mode.allCases[item.tag]) } }
}

/// CALayer backgroundColor must be re-resolved after a system appearance change.
@MainActor
final class TerminalBackgroundView: NSView {
    var terminalColor: NSColor? { didSet { updateColor() } }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; updateColor() }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColor() }
    private func updateColor() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.backgroundColor = (terminalColor ?? NSColor(calibratedWhite: dark ? 0.12 : 0.94, alpha: 1)).cgColor
    }
}

/// A runtime image cache never modifies the signed app or persists remote artwork.
@MainActor
final class ApplicationIconProvider {
    private var cache: [String: NSImage] = [:]
    static func resourceName(for appearance: NSAppearance) -> String {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "Docklark-dark" : "Docklark-light"
    }
    func image(for appearance: NSAppearance) -> NSImage? {
        let name = Self.resourceName(for: appearance)
        if let image = cache[name] { return image }
        guard let image = BrandArtwork.image(dark: name == "Docklark-dark") else { return nil }
        cache[name] = image
        return image
    }
}
