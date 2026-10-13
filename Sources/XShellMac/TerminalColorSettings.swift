import AppKit
import SessionCore

@MainActor
final class TerminalColorSettings: NSObject {
    static let shared = TerminalColorSettings()
    static let changed = Notification.Name("Docklark.TerminalColorsChanged")
    private let defaults: UserDefaults
    private(set) var scheme: TerminalColorScheme
    private var items: [NSMenuItem] = []
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        scheme = TerminalColorScheme(rawValue: defaults.string(forKey: "Docklark.TerminalColorScheme") ?? "") ?? .dark
        super.init()
    }
    func apply(_ scheme: TerminalColorScheme) {
        self.scheme = scheme; defaults.set(scheme.rawValue, forKey: "Docklark.TerminalColorScheme")
        for item in items { item.state = item.representedObject as? String == scheme.rawValue ? .on : .off }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "终端配色"); menu.autoenablesItems = false; items = []
        for scheme in TerminalColorScheme.allCases {
            let item = NSMenuItem(title: scheme.title, action: #selector(selectScheme(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = scheme.rawValue
            item.state = self.scheme == scheme ? .on : .off; items.append(item); menu.addItem(item)
        }
        return menu
    }
    @objc private func selectScheme(_ item: NSMenuItem) {
        if let value = item.representedObject as? String, let scheme = TerminalColorScheme(rawValue: value) { apply(scheme) }
    }
}
