import Foundation

/// One command catalogue for the macOS menu bar and compact workspace toolbar.
/// This file deliberately has no AppKit dependency, so ordering and shortcuts can be tested offline.
public enum WorkspaceMenuSection: String, CaseIterable, Sendable {
    case file, edit, view, tools, tabs, window, help
    public var title: String {
        switch self {
        case .file: L10n.text("common.file")
        case .edit: L10n.text("common.edit")
        case .view: L10n.text("workspace_menu_definition.view")
        case .tools: L10n.text("workspace_menu_definition.tools")
        case .tabs: L10n.text("workspace_menu_definition.tabs")
        case .window: L10n.text("workspace_menu_definition.window")
        case .help: L10n.text("workspace_menu_definition.help")
        }
    }
    public var entries: [WorkspaceMenuEntry] {
        switch self {
        case .file:
            [.command(.newConnection), .command(.connections), .submenu(.recents), .separator,
             .command(.disconnect), .command(.reconnect), .separator, .command(.fileTransfer), .command(.upload)]
        case .edit:
            [.command(.undo), .command(.redo), .separator, .command(.cut), .command(.copy),
             .command(.paste), .command(.selectAll), .command(.clearSelection), .separator, .command(.find)]
        case .view:
            [.submenu(.interfaceRows), .submenu(.appearance), .submenu(.terminalColors), .command(.opacity), .separator,
             .command(.largerFont), .command(.smallerFont), .command(.defaultFont), .separator,
             .command(.focusTerminal), .command(.focusComposer), .separator,
             .command(.alwaysOnTop), .command(.fullScreen)]
        case .tools:
            [.command(.workbenchSettings), .command(.quickSwitch), .command(.connectionSidebar), .command(.saveWorkspace), .separator, .command(.commands), .submenu(.keyboard), .submenu(.terminalBehavior), .submenu(.monitor), .separator,
             .command(.resetTerminal), .command(.localShell), .command(.networkAccess), .command(.enableShellIntegration), .command(.previousCommand),
             .command(.nextCommand), .command(.selectCommandOutput), .command(.terminalDirectory), .separator, .command(.configurationFolder)]
        case .tabs:
            [.command(.newTab), .command(.duplicateTab), .command(.closeTab), .command(.renameTab), .command(.lockTab),
             .command(.closeOtherTabs), .command(.closeRightTabs), .command(.closeGroup), .command(.closeAllTabs),
             .submenu(.tabColor), .submenu(.tabDisplay), .submenu(.tabSort), .separator,
             .command(.previousTab), .command(.nextTab), .submenu(.openTabs), .separator,
             .command(.splitRight), .command(.splitBottom), .command(.detachTab), .submenu(.tabArrangement)]
        case .window:
            [.command(.newWindow), .command(.closeWindow), .separator,
             .command(.terminalHistory), .separator,
             .command(.minimize), .command(.zoom), .command(.bringAllToFront), .submenu(.workspaces)]
        case .help:
            [.command(.help), .command(.website), .command(.reportIssue), .separator,
             .submenu(.logLevel), .command(.openLogs), .command(.exportLogs), .separator, .command(.about)]
        }
    }
}

public enum WorkspaceMenuEntry: Equatable, Sendable {
    case command(WorkspaceMenuCommand), submenu(WorkspaceMenuSubmenu), separator
}

public enum WorkspaceMenuSubmenu: String, CaseIterable, Sendable {
    case recents, appearance, terminalColors, keyboard, monitor, tabColor, openTabs, workspaces, logLevel
    case interfaceRows, tabDisplay, tabSort, tabArrangement, terminalBehavior
    public var title: String {
        switch self {
        case .recents: L10n.text("workspace_menu_definition.recent_connections")
        case .appearance: L10n.text("workspace_menu_definition.appearance")
        case .interfaceRows: L10n.text("workspace.function_rows")
        case .tabDisplay: L10n.text("workspace.tab_display")
        case .tabSort: L10n.text("workspace.sort_tabs")
        case .tabArrangement: L10n.text("workspace.arrangement")
        case .terminalColors: L10n.text("common.terminal_color_scheme")
        case .terminalBehavior: L10n.text("terminal_improvements.behavior")
        case .keyboard: L10n.text("workspace_menu_definition.terminal_keyboard")
        case .monitor: L10n.text("workspace_menu_definition.resource_monitor")
        case .tabColor: L10n.text("common.tab_color")
        case .openTabs: L10n.text("workspace_menu_definition.switch_to_tab")
        case .workspaces: L10n.text("common.workspace_windows")
        case .logLevel: L10n.text("common.log_level")
        }
    }
}

public enum WorkspaceMenuModifier: String, Hashable, Sendable { case command, shift, control, option }
public struct WorkspaceMenuShortcut: Equatable, Hashable, Sendable {
    public let key: String
    public let modifiers: Set<WorkspaceMenuModifier>
    public init(_ key: String, _ modifiers: Set<WorkspaceMenuModifier> = [.command]) {
        self.key = key; self.modifiers = modifiers
    }
}

public enum WorkspaceMenuCommand: String, CaseIterable, Sendable {
    case newConnection, connections, disconnect, reconnect, upload, fileTransfer
    case undo, redo, cut, copy, paste, selectAll, clearSelection, find
    case opacity, largerFont, smallerFont, defaultFont, focusTerminal, focusComposer, alwaysOnTop, fullScreen
    case commands, configurationFolder, resetTerminal, localShell, networkAccess, enableShellIntegration, previousCommand, nextCommand, selectCommandOutput, terminalDirectory
    case newTab, closeTab, renameTab, previousTab, nextTab, splitRight, splitBottom, detachTab
    case duplicateTab, lockTab, closeOtherTabs, closeRightTabs, closeGroup, closeAllTabs
    case newWindow, closeWindow, minimize, zoom, bringAllToFront, terminalHistory
    case help, website, reportIssue, openLogs, exportLogs, about
    case workbenchSettings, quickSwitch, connectionSidebar, saveWorkspace

    public var title: String {
        switch self {
        case .workbenchSettings: L10n.language == .english ? "Workbench settings & automation…" : "工作台设置与自动化…"
        case .quickSwitch: L10n.language == .english ? "Quick switcher…" : "快速切换…"
        case .connectionSidebar: L10n.language == .english ? "Connections sidebar" : "连接侧栏"
        case .saveWorkspace: L10n.language == .english ? "Save workspace…" : "保存工作区…"
        case .newConnection: L10n.text("common.new_connection")
        case .connections: L10n.text("workspace_menu_definition.connection_manager")
        case .disconnect: L10n.text("workspace_menu_definition.disconnect")
        case .reconnect: L10n.text("workspace_menu_definition.reconnect")
        case .upload: L10n.text("workspace_menu_definition.upload_files_to_current_directory_zmodem")
        case .fileTransfer: L10n.text("workspace_menu_definition.sftp_file_transfer")
        case .undo: L10n.text("workspace_menu_definition.undo")
        case .redo: L10n.text("workspace_menu_definition.redo")
        case .cut: L10n.text("workspace_menu_definition.cut")
        case .copy: L10n.text("common.copy")
        case .paste: L10n.text("common.paste")
        case .selectAll: L10n.text("common.select_all")
        case .clearSelection: L10n.text("workspace_menu_definition.clear_terminal_selection")
        case .find: L10n.text("common.find")
        case .opacity: L10n.text("common.window_opacity")
        case .largerFont: L10n.text("workspace_menu_definition.increase_terminal_font_size")
        case .smallerFont: L10n.text("workspace_menu_definition.decrease_terminal_font_size")
        case .defaultFont: L10n.text("workspace_menu_definition.reset_font_size_14")
        case .focusTerminal: L10n.text("workspace_menu_definition.focus_terminal")
        case .focusComposer: L10n.text("workspace_menu_definition.focus_command_composer")
        case .alwaysOnTop: L10n.text("workspace_menu_definition.keep_window_on_top")
        case .fullScreen: L10n.text("workspace_menu_definition.toggle_full_screen")
        case .enableShellIntegration: L10n.text("terminal_improvements.shell_integration")
        case .networkAccess: L10n.text("terminal_improvements.network_access")
        case .resetTerminal: L10n.text("terminal_improvements.reset")
        case .localShell: L10n.text("terminal_improvements.local_shell")
        case .previousCommand: L10n.text("terminal_improvements.previous_command")
        case .nextCommand: L10n.text("terminal_improvements.next_command")
        case .selectCommandOutput: L10n.text("terminal_improvements.select_output")
        case .terminalDirectory: L10n.text("terminal_improvements.sftp_directory")
        case .commands: L10n.text("workspace_menu_definition.quick_commands")
        case .configurationFolder: L10n.text("workspace_menu_definition.show_configuration_file_in_finder")
        case .newTab: L10n.text("workspace_menu_definition.new_tab_quick_connect")
        case .duplicateTab: L10n.text("workspace.duplicate_session")
        case .lockTab: L10n.text("workspace.lock_tab")
        case .closeOtherTabs: L10n.text("workspace.close.others")
        case .closeRightTabs: L10n.text("workspace.close.right")
        case .closeGroup: L10n.text("workspace.close.group")
        case .closeAllTabs: L10n.text("workspace.close.window")
        case .closeTab: L10n.text("workspace_menu_definition.close_tab")
        case .renameTab: L10n.text("workspace_menu_definition.rename_tab")
        case .previousTab: L10n.text("workspace_menu_definition.previous_tab")
        case .nextTab: L10n.text("workspace_menu_definition.next_tab")
        case .splitRight: L10n.text("workspace_menu_definition.split_vertically")
        case .splitBottom: L10n.text("workspace_menu_definition.split_horizontally")
        case .detachTab: L10n.text("workspace_menu_definition.move_tab_to_new_window")
        case .newWindow: L10n.text("workspace_menu_definition.new_window")
        case .terminalHistory: L10n.text("terminal_history.title")
        case .closeWindow: L10n.text("common.close_window")
        case .minimize: L10n.text("workspace_menu_definition.minimize")
        case .zoom: L10n.text("workspace_menu_definition.zoom")
        case .bringAllToFront: L10n.text("workspace_menu_definition.bring_all_to_front")
        case .help: L10n.text("workspace_menu_definition.docklark_help")
        case .website: L10n.text("workspace_menu_definition.visit_docklark_website")
        case .reportIssue: L10n.text("workspace_menu_definition.report_an_issue_on_github")
        case .openLogs: L10n.text("workspace_menu_definition.open_logs_folder")
        case .exportLogs: L10n.text("workspace_menu_definition.export_diagnostic_logs")
        case .about: L10n.text("workspace_menu_definition.about_docklark")
        }
    }
    public var shortcut: WorkspaceMenuShortcut? {
        switch self {
        case .quickSwitch: .init("p", [.command, .shift])
        case .workbenchSettings: .init(",", [.command, .option])
        case .newConnection: .init("n", [.command, .shift])
        case .connections: .init("o")
        case .reconnect: .init("r", [.control, .shift])
        case .upload: .init("u", [.command, .shift])
        case .fileTransfer: .init("f", [.command, .shift])
        case .undo: .init("z")
        case .redo: .init("z", [.command, .shift])
        case .cut: .init("x")
        case .copy: .init("c")
        case .paste: .init("v")
        case .selectAll: .init("a")
        case .find: .init("f")
        case .largerFont: .init("=")
        case .smallerFont: .init("-")
        case .defaultFont: .init("0")
        case .fullScreen: .init("f", [.command, .control])
        case .resetTerminal: .init("k", [.command, .shift])
        case .previousCommand: .init("\u{F700}", [.command, .option])
        case .nextCommand: .init("\u{F701}", [.command, .option])
        case .commands: .init(",")
        case .newTab: .init("t")
        case .closeTab: .init("w")
        case .previousTab: .init("[", [.command, .shift])
        case .nextTab: .init("]", [.command, .shift])
        case .newWindow: .init("n")
        case .closeWindow: .init("w", [.command, .shift])
        case .minimize: .init("m")
        default: nil
        }
    }
    /// These commands must stay in AppKit's responder chain, including in editors and sheets.
    public var responderAction: String? {
        switch self {
        case .undo: "undo:"
        case .redo: "redo:"
        case .cut: "cut:"
        case .copy: "copy:"
        case .paste: "paste:"
        default: nil
        }
    }
}

public enum WorkspaceMenuRules {
    public static let defaultFontSize = 14.0
    public static func fontSize(current: Double, delta: Double) -> Double {
        let value = current.isFinite && delta.isFinite ? current + delta : defaultFontSize
        return min(48, max(8, value))
    }
    /// Window/terminal titles can originate remotely. Render bounded plain text, not control characters.
    public static func displayTitle(_ text: String) -> String {
        let clean = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? L10n.text("workspace_menu_definition.untitled") : String(clean.prefix(80))
    }
}
