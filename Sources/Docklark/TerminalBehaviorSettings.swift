import AppKit
import SessionCore

/// Global preferences are read when an action starts; no connection secrets or
/// shell environment are persisted here.
@MainActor
final class TerminalBehaviorSettings {
    static let shared = TerminalBehaviorSettings()
    enum Option: String, CaseIterable {
        case visualBell, audibleBell, clipboardWrite, clipboardRead, autoLocal, completionBell
        var defaultValue: Bool { self == .visualBell || self == .autoLocal }
        var title: String { L10n.text("terminal_improvements." + rawValue) }
    }
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    subscript(_ option: Option) -> Bool {
        get { (defaults.object(forKey: "Docklark.Terminal." + option.rawValue) as? Bool) ?? option.defaultValue }
        set { defaults.set(newValue, forKey: "Docklark.Terminal." + option.rawValue) }
    }
    func menu() -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        for option in Option.allCases {
            let item = ActionMenuItem(option.title) { [weak self] in
                guard let self else { return }; self[option].toggle()
            }
            item.state = self[option] ? .on : .off; menu.addItem(item)
        }
        return menu
    }
}
