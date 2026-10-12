import AppKit

@main
@MainActor
struct AppMain {
    static func main() {
        let application = NSApplication.shared
        let delegate = ApplicationDelegate()
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [SessionWindowController] = []
    private var quitPending = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        newWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func newWindow(_ sender: Any?) {
        guard !quitPending else { return }
        let controller = SessionWindowController()
        controller.onClosed = { [weak self, weak controller] in
            self?.controllers.removeAll { $0 === controller }
        }
        controller.onSessionChanged = { [weak self] in self?.finishQuitIfReady() }
        controllers.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controllers.contains(where: { $0.hasRunningSession }) else { return .terminateNow }
        if quitPending { return .terminateLater }
        let alert = NSAlert()
        alert.messageText = "退出并断开所有本应用的连接？"
        alert.informativeText = "只处理本应用创建的 SSH 进程，不终止其他终端中的 SSH。"
        alert.addButton(withTitle: "断开并退出")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        quitPending = true
        controllers.forEach { $0.stopSession() }
        return .terminateLater
    }

    private func finishQuitIfReady() {
        if quitPending && !controllers.contains(where: { $0.hasRunningSession }) {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    private func buildMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "XShellMac")
        appMenu.addItem(withTitle: "退出 XShellMac", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu; menu.addItem(appItem)
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        let newItem = fileMenu.addItem(withTitle: "新建连接窗口", action: #selector(newWindow(_:)), keyEquivalent: "n")
        newItem.target = self
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu; menu.addItem(fileItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        for (title, action, key) in [("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        editItem.submenu = editMenu; menu.addItem(editItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu; menu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = menu
    }
}
