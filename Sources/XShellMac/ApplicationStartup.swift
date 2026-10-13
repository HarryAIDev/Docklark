import AppKit
import SessionCore

@MainActor
enum ApplicationStartup {
    // Deliberately preserve the existing identifier: a rename must not create a second app identity.
    static let bundleIdentifier = "dev.harry.xshellmac.prototype"
    private static var processLock: CatalogLock?

    static func isInstallerCopy(_ url: URL, readOnlyVolume: Bool? = nil) -> Bool {
        let path = url.standardizedFileURL.path
        if path.contains("/AppTranslocation/") { return true }
        guard path.hasPrefix("/Volumes/") else { return false }
        return readOnlyVolume ?? ((try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false)
    }
    private static func handleExistingInstance() -> Bool {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first(where: { $0.processIdentifier != ownPID && !$0.isTerminated && $0.activationPolicy == .regular }) else { return false }
        guard let url = existing.bundleURL,
              url.resolvingSymlinksInPath() == Bundle.main.bundleURL.resolvingSymlinksInPath() else {
            NSApp.activate(ignoringOtherApps: true)
            message("另一份 Docklark / XShellMac 仍在运行",
                    "正在运行的程序：\n\(existing.bundleURL?.path ?? "无法确定位置")\n\n请先退出这份程序，再打开当前版本。关闭窗口不等于退出，请使用应用菜单中的“退出”或 ⌘Q。")
            return true
        }
        // Activation alone does not send a reopen event when the last window was closed.
        // Opening the bundle lets the running app restore its workspace without a second catalog.
        if !NSWorkspace.shared.open(url) {
            NSApp.activate(ignoringOtherApps: true)
            message("无法恢复 Docklark 窗口", "请退出正在运行的 Docklark 后重新打开。\n\n\(url.path)")
        }
        return true
    }
    static func prepare() -> Bool {
        if handleExistingInstance() { return false }
        if isInstallerCopy(Bundle.main.bundleURL) {
            let candidates = [URL(fileURLWithPath: "/Applications/Docklark.app"),
                              FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Docklark.app")]
            let installed = candidates.first { Bundle(url: $0)?.bundleIdentifier == bundleIdentifier }
            let alert = NSAlert(); alert.messageText = "请先将 Docklark 安装到应用程序"
            alert.informativeText = "当前启动的是安装镜像中的副本。请将 Docklark 拖到右侧 Applications；更新时选择“替换”，完成后推出安装镜像，再打开应用程序中的 Docklark。\n\n安装镜像中的副本不会打开配置或建立 SSH 连接。"
            alert.addButton(withTitle: "知道了")
            if installed != nil { alert.addButton(withTitle: "打开已安装版本") }
            if alert.runModal() == .alertSecondButtonReturn, let installed { NSWorkspace.shared.open(installed) }
            return false
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        do {
            processLock = try CatalogLock(url: support.appendingPathComponent("XShellMac/application.lock"))
            return true
        } catch {
            if !handleExistingInstance() {
                NSApp.activate(ignoringOtherApps: true)
                message("Docklark 未重复启动", error.localizedDescription)
            }
            return false
        }
    }
}
