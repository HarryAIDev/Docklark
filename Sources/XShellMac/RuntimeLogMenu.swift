import AppKit
import SessionCore

@MainActor
enum RuntimeLogMenu {
    /// Injectable callbacks let native menu tests change an isolated logger, not user preferences.
    static func make(current: RuntimeLog.Verbosity = RuntimeLog.shared.verbosity,
                     select: @escaping (RuntimeLog.Verbosity) -> Void = { RuntimeDiagnostics.shared.setVerbosity($0) }) -> NSMenu {
        let menu = NSMenu(title: "日志等级"); menu.autoenablesItems = false
        for level in RuntimeLog.Verbosity.allCases {
            let item = ActionMenuItem(level.title) { select(level) }
            item.identifier = NSUserInterfaceItemIdentifier("Docklark.LogLevel." + level.rawValue)
            item.state = current == level ? .on : .off
            item.toolTip = level == .debug
                ? "立即生效并记住选择；记录操作步骤和诊断元数据，不记录密码、终端内容或文件内容。"
                : "记录关键运行事件、警告和错误；正常轮询抽样，相同错误合并。"
            menu.addItem(item)
        }
        return menu
    }
}
