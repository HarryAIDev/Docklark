import AppKit
import Darwin

@main
@MainActor
struct AppMain {
    static func main() {
        if let result = SessionBridgeHelper.runIfRequested() { Darwin.exit(result) }
        // OpenSSH invokes the same signed executable in accessory mode, before catalog/singleton setup.
        if SSHAskPass.isInvocation { Darwin.exit(SSHAskPass.run()) }
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        #if DEBUG
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkOfflinePreview") as? Bool == true {
            WorkspacePreview.run(application); return
        }
        #endif
        guard ApplicationStartup.prepare() else { return }
        let delegate = ApplicationDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private let appearanceSettings = AppearanceSettings()
    private let store: CatalogStore
    private let recents: RecentConnectionsStore
    private var controllers: [SessionWindowController] = []
    private weak var focused: SessionWindowController?
    private var connections: CatalogManagerController?
    private var commands: CatalogManagerController?
    private var quitPending = false
    init(store: CatalogStore = CatalogStore(), recents: RecentConnectionsStore = .shared) {
        self.store = store; self.recents = recents
        super.init()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if store.lockedByAnotherInstance {
            message("已有 Docklark 副本正在运行", "请先退出旧副本，再从应用程序打开 Docklark。原配置未被覆盖，也不需要删除 catalog.json。")
            NSApp.terminate(nil); return
        }
        appearanceSettings.apply(appearanceSettings.mode)
        TerminalColorSettings.shared.configure(store: store)
        buildMenu()
        store.onChange = { [weak self] in
            guard let self else { return }
            self.connections?.reload(); self.commands?.reload()
        }
        newWindow(nil); NSApp.activate(ignoringOtherApps: true)
        if let error = store.loadError { message("未覆盖原配置", "\(error)\n配置处于只读保护状态。\n\(store.file.url.path)") }
    }
    private func workspace() -> SessionWindowController? { focused ?? controllers.first }
    @objc private func newWindow(_ sender: Any?) { _ = makeWindow() }
    private func makeWindow(showsStartPage: Bool = true) -> SessionWindowController? {
        guard !quitPending else { return nil }
        let controller = SessionWindowController(store: store, recents: recents, showsStartPage: showsStartPage)
        controller.onClosed = { [weak self, weak controller] in
            guard let self else { return }
            self.controllers.removeAll { $0 === controller }
            if self.focused === controller { self.focused = self.controllers.last }
        }
        controller.onFocused = { [weak self, weak controller] in self?.focused = controller }
        controller.onSessionChanged = { [weak self] in self?.finishQuitIfReady() }
        controller.onCreateDetachedWindow = { [weak self] in self?.makeWindow(showsStartPage: false) }
        controller.onNewWindow = { [weak self] in self?.newWindow(nil) }
        controller.onManageConnections = { [weak self] in self?.manageConnections(nil) }
        controller.onManageCommands = { [weak self] in self?.manageCommands(nil) }
        controllers.append(controller); focused = controller
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }
    @objc private func newTab(_ sender: Any?) {
        if let workspace = workspace() { workspace.addHomeTab(); workspace.window?.makeKeyAndOrderFront(nil) }
        else { newWindow(nil) }
    }
    @objc private func newConnection(_ sender: Any?) {
        if workspace() == nil { newWindow(nil) }; workspace()?.createConnection()
    }
    @objc private func manageConnections(_ sender: Any?) {
        if connections == nil {
            let controller = CatalogManagerController(kind: .connections, store: store)
            controller.onConnect = { [weak self] profile in
                guard let self else { return }
                if self.workspace() == nil { self.newWindow(nil) }
                self.workspace()?.open(profile); self.workspace()?.window?.makeKeyAndOrderFront(nil)
            }
            connections = controller
        }
        connections?.reload(); connections?.showWindow(nil); connections?.window?.makeKeyAndOrderFront(nil)
    }
    @objc private func manageCommands(_ sender: Any?) {
        if commands == nil { commands = CatalogManagerController(kind: .commands, store: store) }
        commands?.reload(); commands?.showWindow(nil); commands?.window?.makeKeyAndOrderFront(nil)
    }
    @objc private func closeTab(_ sender: Any?) {
        if NSApp.keyWindow === workspace()?.window { workspace()?.closeSelected() }
        else { NSApp.keyWindow?.performClose(nil) }
    }
    @objc private func nextTab(_ sender: Any?) { workspace()?.selectRelative(1) }
    @objc private func previousTab(_ sender: Any?) { workspace()?.selectRelative(-1) }
    @objc private func about(_ sender: Any?) {
        let alert = NSAlert(); alert.messageText = AppIdentity.name
        alert.informativeText = AppIdentity.aboutText
        let site = ActionButton("访问 docklark.com") { NSWorkspace.shared.open(AppIdentity.website) }
        site.frame.size = NSSize(width: 210, height: 30); alert.accessoryView = site
        alert.addButton(withTitle: "关闭"); alert.runModal()
    }
    @objc private func find(_ sender: Any?) { workspace()?.showSearch() }
    @objc private func reconnect(_ sender: Any?) { workspace()?.reconnectSelected() }
    @objc private func help(_ sender: Any?) {
        message("Docklark \(AppIdentity.version) · 使用说明",
            "顶部收藏 → 快速连接 / 多标签终端 → 快捷命令。文件传输时自动弹出进度窗口。\n⌘N 新窗口；⌘T 快速连接新标签；⌘O 连接管理；⌘W 关闭标签。终端默认黑底，可在“外观 → 终端配色”或连接编辑窗口设置。\n\n断开后在同一标签返回本地终端；手动 ssh 可连接新目标，重连跟随最近目标。撰写框回车执行、Shift + 回车换行，执行后清空并保留焦点。终端 Ctrl+C 中断输入 / 程序，Home / End 移到行首 / 行尾。拖拽上传发送 rz -E；远端 sz 下载。同名文件自动改名。每文件≤512 MiB，每批≤256文件/2 GiB。\n\n取消或协议错误会断开当前会话，防止二进制尾数据被当成命令；其他会话不受影响。新建连接可选择密码或私钥；密码保存在 macOS 钥匙串。密码认证的重试、主机指纹和验证码通过图形提示确认，旧连接仍可保留终端交互。终端内 sudo/su 等提示不属于 SSH 登录认证，不会自动填充密码。\n\n不支持云同步、SFTP 浏览器、断点续传或目录拖拽。配置：\(store.file.url.path)\n已实现的功能仍需本机联合验收；不用于未经验证的生产变更。")
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !quitPending else { return false }
        if controllers.isEmpty { newWindow(nil) }
        if let window = workspace()?.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        sender.activate(ignoringOtherApps: true)
        return false // The workspace was restored explicitly; AppKit need not choose another window.
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controllers.contains(where: { $0.hasRunningSession }) else {
            controllers.forEach { $0.stopSession() }; return .terminateNow
        }
        if quitPending { return .terminateLater }
        guard confirm("退出并断开全部工作窗口？", "本应用的 SSH 和文件传输会结束。不会终止其他终端的 SSH。", accept: "断开并退出") else { return .terminateCancel }
        quitPending = true; controllers.forEach { $0.stopSession() }
        return .terminateLater
    }
    private func finishQuitIfReady() {
        if quitPending && !controllers.contains(where: { $0.hasRunningSession }) { NSApp.reply(toApplicationShouldTerminate: true) }
    }
    private func buildMenu() {
        let menu = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(); let sub = NSMenu(title: title); item.submenu = sub; menu.addItem(item); return sub
        }
        func own(_ title: String, _ action: Selector, _ key: String, in sub: NSMenu, modifiers: NSEvent.ModifierFlags = .command) {
            let item = sub.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self; item.keyEquivalentModifierMask = modifiers
        }
        let app = submenu("Docklark")
        own("关于 Docklark", #selector(about(_:)), "", in: app)
        app.addItem(.separator())
        app.addItem(withTitle: "退出 Docklark", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("会话")
        own("新建独立窗口", #selector(newWindow(_:)), "n", in: file)
        own("新标签 / 快速连接", #selector(newTab(_:)), "t", in: file)
        own("连接管理", #selector(manageConnections(_:)), "o", in: file)
        own("新建连接配置", #selector(newConnection(_:)), "n", in: file, modifiers: [.command, .shift])
        own("关闭当前标签", #selector(closeTab(_:)), "w", in: file)
        let close = file.addItem(withTitle: "关闭当前窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        close.keyEquivalentModifierMask = [.command, .shift]
        let edit = submenu("编辑")
        for (title, action, key) in [("撤销", "undo:", "z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        own("查找…", #selector(find(_:)), "f", in: edit)
        own("重新连接", #selector(reconnect(_:)), "r", in: edit, modifiers: [.control, .shift])
        own("管理快捷命令", #selector(manageCommands(_:)), ",", in: edit)
        let view = submenu("外观")
        let theme = NSMenuItem(title: "界面主题", action: nil, keyEquivalent: "")
        theme.submenu = appearanceSettings.makeMenu(); view.addItem(theme)
        let terminalTheme = NSMenuItem(title: "终端配色", action: nil, keyEquivalent: "")
        terminalTheme.submenu = TerminalColorSettings.shared.makeMenu(); view.addItem(terminalTheme)
        view.addItem(WindowOpacitySettings.shared.makeMenuItem())
        let window = submenu("窗口")
        own("下一个标签", #selector(nextTab(_:)), "]", in: window, modifiers: [.command, .shift])
        own("上一个标签", #selector(previousTab(_:)), "[", in: window, modifiers: [.command, .shift])
        window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.windowsMenu = window
        let helpMenu = submenu("帮助"); own("功能范围与操作说明", #selector(help(_:)), "", in: helpMenu)
        NSApp.mainMenu = menu
    }
}
