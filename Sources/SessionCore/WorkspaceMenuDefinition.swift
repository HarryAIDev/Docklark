import Foundation

/// One command catalogue for the macOS menu bar and compact workspace toolbar.
/// This file deliberately has no AppKit dependency, so ordering and shortcuts can be tested offline.
public enum WorkspaceMenuSection: String, CaseIterable, Sendable {
    case file, edit, view, tools, tabs, window, help
    public var title: String {
        switch self {
        case .file: "文件"
        case .edit: "编辑"
        case .view: "查看"
        case .tools: "工具"
        case .tabs: "选项卡"
        case .window: "窗口"
        case .help: "帮助"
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
            [.submenu(.appearance), .submenu(.terminalColors), .command(.opacity), .separator,
             .command(.largerFont), .command(.smallerFont), .command(.defaultFont), .separator,
             .command(.focusTerminal), .command(.focusComposer), .separator,
             .command(.alwaysOnTop), .command(.fullScreen)]
        case .tools:
            [.command(.commands), .submenu(.keyboard), .submenu(.monitor), .separator, .command(.configurationFolder)]
        case .tabs:
            [.command(.newTab), .command(.closeTab), .command(.renameTab), .submenu(.tabColor), .separator,
             .command(.previousTab), .command(.nextTab), .submenu(.openTabs), .separator,
             .command(.splitRight), .command(.splitBottom), .command(.detachTab)]
        case .window:
            [.command(.newWindow), .command(.closeWindow), .separator,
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
    public var title: String {
        switch self {
        case .recents: "最近的连接"
        case .appearance: "界面主题"
        case .terminalColors: "终端配色"
        case .keyboard: "终端键盘"
        case .monitor: "资源监控"
        case .tabColor: "选项卡颜色"
        case .openTabs: "切换到标签"
        case .workspaces: "工作窗口"
        case .logLevel: "日志等级"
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
    case commands, configurationFolder
    case newTab, closeTab, renameTab, previousTab, nextTab, splitRight, splitBottom, detachTab
    case newWindow, closeWindow, minimize, zoom, bringAllToFront
    case help, website, reportIssue, openLogs, exportLogs, about

    public var title: String {
        switch self {
        case .newConnection: "新建连接…"
        case .connections: "连接管理…"
        case .disconnect: "断开当前连接…"
        case .reconnect: "重新连接…"
        case .upload: "上传文件到当前目录（ZMODEM）…"
        case .fileTransfer: "文件传输（SFTP）…"
        case .undo: "撤销"
        case .redo: "重做"
        case .cut: "剪切"
        case .copy: "复制"
        case .paste: "粘贴"
        case .selectAll: "全选"
        case .clearSelection: "取消终端选择"
        case .find: "查找…"
        case .opacity: "窗口透明度…"
        case .largerFont: "放大终端字体"
        case .smallerFont: "缩小终端字体"
        case .defaultFont: "恢复默认字号（14）"
        case .focusTerminal: "聚焦当前终端"
        case .focusComposer: "聚焦命令撰写框"
        case .alwaysOnTop: "窗口置顶"
        case .fullScreen: "进入 / 退出全屏"
        case .commands: "快捷命令管理…"
        case .configurationFolder: "在 Finder 中显示配置文件"
        case .newTab: "新标签 / 快速连接"
        case .closeTab: "关闭当前标签"
        case .renameTab: "重命名当前标签…"
        case .previousTab: "上一个标签"
        case .nextTab: "下一个标签"
        case .splitRight: "垂直分割（左右）"
        case .splitBottom: "水平分割（上下）"
        case .detachTab: "将当前标签移到新窗口"
        case .newWindow: "新建独立窗口"
        case .closeWindow: "关闭当前窗口"
        case .minimize: "最小化"
        case .zoom: "缩放窗口"
        case .bringAllToFront: "前置全部窗口"
        case .help: "功能范围与操作说明"
        case .website: "访问 Docklark 官网"
        case .reportIssue: "反馈问题（GitHub）"
        case .openLogs: "打开日志目录"
        case .exportLogs: "导出诊断日志…"
        case .about: "关于 Docklark"
        }
    }
    public var shortcut: WorkspaceMenuShortcut? {
        switch self {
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
        return clean.isEmpty ? "未命名" : String(clean.prefix(80))
    }
}
