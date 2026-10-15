import AppKit
import SessionCore

@MainActor
final class LanguageSettings: NSObject {
    let activeLanguage: AppLanguage
    private(set) var selectedLanguage: AppLanguage
    private let defaults: UserDefaults
    private let notify: (String, String) -> Bool
    private let restart: () -> Void
    private var items: [NSMenuItem] = []

    init(defaults: UserDefaults = .standard, activeLanguage: AppLanguage = L10n.language,
         notify: @escaping (String, String) -> Bool = { makeRestartPrompt($0, $1).runModal() == .alertFirstButtonReturn },
         restart: @escaping () -> Void = { ApplicationRelaunch.shared.request() }) {
        self.defaults = defaults; self.activeLanguage = activeLanguage; self.notify = notify; self.restart = restart
        selectedLanguage = defaults.string(forKey: AppLanguage.preferenceKey).flatMap(AppLanguage.init(rawValue:)) ?? activeLanguage
        super.init()
    }

    /// An app-local, volatile preference lets AppKit use the launch language without changing macOS or shell locales.
    static func prepareNativeInterface() {
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleLanguages"] = [L10n.language.rawValue]
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    func makeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: L10n.text("language.menu"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: item.title); menu.autoenablesItems = false; items = []
        for language in AppLanguage.allCases {
            let entry = NSMenuItem(title: language.nativeName, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            entry.target = self; entry.representedObject = language.rawValue
            entry.state = language == selectedLanguage ? .on : .off
            items.append(entry); menu.addItem(entry)
        }
        item.submenu = menu; return item
    }

    func select(_ language: AppLanguage) {
        guard selectedLanguage != language else { return }
        selectedLanguage = language; defaults.set(language.rawValue, forKey: AppLanguage.preferenceKey)
        for item in items { item.state = item.representedObject as? String == language.rawValue ? .on : .off }
        if language != activeLanguage {
            if notify(L10n.text("language.updated"), L10n.text("language.next_launch")) { restart() }
        }
    }

    static func makeRestartPrompt(_ title: String, _ detail: String) -> NSAlert {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
        alert.addButton(withTitle: L10n.text("language.restart_now")).keyEquivalent = "\r"
        alert.addButton(withTitle: L10n.text("language.restart_later")).keyEquivalent = "\u{1b}"
        return alert
    }

    @objc private func selectLanguage(_ item: NSMenuItem) {
        if let value = item.representedObject as? String, let language = AppLanguage(rawValue: value) { select(language) }
    }
}
