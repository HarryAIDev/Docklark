import AppKit
import Darwin
import SessionCore

@main
@MainActor
struct AppMain {
    static func main() {
        if let result = SessionBridgeHelper.runIfRequested() { Darwin.exit(result) }
        // OpenSSH invokes the same signed executable in accessory mode, before catalog/singleton setup.
        if SSHAskPass.isInvocation { Darwin.exit(SSHAskPass.run()) }
        let application = DocklarkApplication.shared
        application.setActivationPolicy(.regular)
        #if DEBUG
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkOfflinePreview") as? Bool == true {
            WorkspacePreview.run(application); return
        }
        #endif
        RuntimeDiagnostics.shared.start()
        guard ApplicationStartup.prepare() else {
            RuntimeLog.shared.record(.warning, "app", "startup_aborted"); return
        }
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
    private lazy var menuController = WorkspaceMenuController(
        appearance: appearanceSettings, store: store,
        windows: { [weak self] in self?.controllers ?? [] },
        newWindow: { [weak self] in self?.newWindow(nil) },
        manageConnections: { [weak self] in self?.manageConnections(nil) },
        manageCommands: { [weak self] in self?.manageCommands(nil) },
        showHelp: { [weak self] in self?.help(nil) },
        showAbout: { [weak self] in self?.about(nil) },
        isQuitting: { [weak self] in self?.quitPending ?? true })
    init(store: CatalogStore = CatalogStore(), recents: RecentConnectionsStore = .shared) {
        self.store = store; self.recents = recents
        super.init()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if store.lockedByAnotherInstance {
            RuntimeLog.shared.record(.warning, "app", "catalog_locked")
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
        if let error = RuntimeDiagnostics.shared.storageError {
            message("运行日志暂不可用", "\(error)\n终端仍可使用；请检查 \(RuntimeDiagnostics.defaultDirectory.path) 的权限和磁盘空间。")
        }
        if store.loadError != nil { RuntimeLog.shared.record(.error, "app", "catalog_read_only") }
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
        menuController.installMenuRow(in: controller)
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
        return controller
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
    @objc private func about(_ sender: Any?) {
        let alert = NSAlert(); alert.messageText = AppIdentity.name
        alert.informativeText = AppIdentity.aboutText
        let site = ActionButton("访问 docklark.com") { NSWorkspace.shared.open(AppIdentity.website) }
        site.frame.size = NSSize(width: 210, height: 30); alert.accessoryView = site
        alert.addButton(withTitle: "关闭"); alert.runModal()
    }
    @objc private func help(_ sender: Any?) {
        message("Docklark \(AppIdentity.version) · 使用说明",
            "程序内顶部与 macOS 系统菜单共用“文件、编辑、查看、工具、选项卡、窗口、帮助”。终端操作只作用于激活的工作窗口；复制粘贴跟随当前输入控件。顶部收藏 → 快速连接 / 多标签终端 → 快捷命令。文件传输时自动弹出进度窗口。\n⌘N 新窗口；⌘T 快速连接新标签；⌘O 连接管理；⌘W 关闭标签。终端默认黑底，可在“查看 → 终端配色”或连接编辑窗口设置。\n\n断开后在同一标签返回本地终端；手动 ssh 可连接新目标，重连跟随最近目标。撰写框回车执行、Shift + 回车换行，执行后清空并保留焦点。终端 Ctrl+C 中断输入 / 程序，Home / End 移到行首 / 行尾。拖拽上传发送 rz -E；远端 sz 下载。同名文件自动改名。每文件≤512 MiB，每批≤256文件/2 GiB。\n\n取消或协议错误会断开当前会话，防止二进制尾数据被当成命令；其他会话不受影响。连接管理中使用“新建 ▾”创建连接或目录，支持批量收藏、移动、导入导出及密钥管理；属性中可设置保活、压缩和端口转发。新建连接可选择密码或私钥；密码保存在 macOS 钥匙串。密码认证的重试、主机指纹和验证码通过图形提示确认，旧连接仍可保留终端交互。终端内 sudo/su 等提示不属于 SSH 登录认证，不会自动填充密码。\n\n选项卡菜单支持同组选项卡分屏（至少两个标签且空间足够）、移到新窗口、重命名和颜色；移动不会重连 SSH。查看菜单可调整当前终端字号、切换全屏或窗口置顶；工具菜单可设置监控间隔（默认 5 秒）和暂停。\n\n文件 → 文件传输（SFTP）可浏览当前 SSH 入口的目录；SFTP 与监控复用已认证连接，不跟随终端内 cd / ssh / sudo 或堡垒机资产切换。帮助菜单可打开日志目录或导出诊断日志；日志只记录运行元数据，不记录终端内容、密码或私钥。\n\n不支持云同步、断点续传或终端目录拖拽。配置：\(store.file.url.path)\n已实现的功能仍需本机联合验收；不用于未经验证的生产变更。")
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
    func applicationWillTerminate(_ notification: Notification) {
        RuntimeLog.shared.record(.info, "app", "terminated")
        RuntimeLog.shared.stop()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        RuntimeLog.shared.record(.info, "app", "quit_requested")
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
        RuntimeDiagnostics.shared.sessions = { [weak self] in self?.controllers.flatMap { $0.sessions } ?? [] }
        RuntimeDiagnostics.shared.observeWorkspaces()
        menuController.installSystemMenu()
    }
}
