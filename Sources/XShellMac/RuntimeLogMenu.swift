import AppKit
import SessionCore

@MainActor
enum RuntimeLogMenu {
    /// Injectable callbacks let native menu tests change an isolated logger, not user preferences.
    static func make(current: RuntimeLog.Verbosity = RuntimeLog.shared.verbosity,
                     select: @escaping (RuntimeLog.Verbosity) -> Void = { RuntimeDiagnostics.shared.setVerbosity($0) }) -> NSMenu {
        let menu = NSMenu(title: L10n.text("common.log_level")); menu.autoenablesItems = false
        for level in RuntimeLog.Verbosity.allCases {
            let item = ActionMenuItem(level.title) { select(level) }
            item.identifier = NSUserInterfaceItemIdentifier("Docklark.LogLevel." + level.rawValue)
            item.state = current == level ? .on : .off
            item.toolTip = level == .debug
                ? L10n.text("runtime_log_menu.applies_immediately_and_saves_your_choice_records_operations_and")
                : L10n.text("runtime_log_menu.records_key_runtime_events_warnings_and_errors_routine_polling")
            menu.addItem(item)
        }
        return menu
    }
}
