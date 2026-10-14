#if DEBUG
import AppKit
import SessionCore

/// Isolated developer UI fixture. Enabled only by a separately stamped Debug preview bundle.
/// Never opens a real catalog or starts SSH; the release executable has no preview entry point.
@MainActor
enum WorkspacePreview {
    static func run(_ application: NSApplication) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkPreview-\(UUID())")
        let delegate = PreviewDelegate(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")))
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private final class PreviewDelegate: NSObject, NSApplicationDelegate {
    let store: CatalogStore
    private var controllers: [SessionWindowController] = []
    private let appearance = AppearanceSettings()
    private var transfers: [TransferWindowController] = []
    private let sftpSession = OfflineSFTPSession()
    private var sftpBrowser: SFTPBrowserWindowController?
    init(store: CatalogStore) { self.store = store }
    func applicationDidFinishLaunching(_ notification: Notification) {
        TerminalColorSettings.shared.configure(store: store)
        let menu = NSMenu(), item = NSMenuItem()
        let appMenu = NSMenu(); item.submenu = appMenu; menu.addItem(item)
        let theme = NSMenuItem(title: "主题", action: nil, keyEquivalent: "")
        theme.submenu = appearance.makeMenu(); appMenu.addItem(theme)
        let terminalTheme = NSMenuItem(title: "终端配色", action: nil, keyEquivalent: "")
        terminalTheme.submenu = TerminalColorSettings.shared.makeMenu(); appMenu.addItem(terminalTheme)
        appMenu.addItem(WindowOpacitySettings.shared.makeMenuItem())
        for (title, action, key) in [("新标签", #selector(newHome), "t"), ("预览终端配色", #selector(previewColors), "1"),
                                     ("预览上传窗口", #selector(previewUpload), "2"), ("预览下载窗口", #selector(previewDownload), "3")] {
            let entry = appMenu.addItem(withTitle: title, action: action, keyEquivalent: key); entry.target = self
        }
        appMenu.addItem(withTitle: "退出离线预览", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu; appearance.apply(.dark)
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkSFTPPreview") as? Bool == true {
            let browser = SFTPBrowserWindowController(session: sftpSession)
            sftpBrowser = browser; browser.showOfflinePreview(); NSApp.activate(ignoringOtherApps: true); return
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkHomePreview") as? Bool == true {
            appearance.apply(.light)
            for (index, name) in ["开发服务器", "JumpServer 堡垒机", "日志中心", "测试环境", "编译机", "运维入口", "数据库", "文件服务", "监控平台", "备用连接"].enumerated() {
                store.upsert(ConnectionProfile(name: name, host: "host\(index).invalid", username: "demo"))
            }
            _ = makeWindow(); NSApp.activate(ignoringOtherApps: true); return
        }
        let window = makeWindow()
        for (index, name) in ["开发服务器", "日志监控", "数据库", "备用连接"].enumerated() {
            window.open(ConnectionProfile(name: name, host: "example.invalid", username: "offline"), startImmediately: false)
            window.selected?.terminal.canReconnect = { false }
            window.selected?.terminal.onReconnect = nil
            window.selected?.terminal.feed(text: "DOCKLARK · OFFLINE UI TEST\r\n\r\n[\(index + 1)] \(name)\r\nserver-01 target ready\r\nserver-02 target ready\r\n中文 target 匹配\r\n")
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func newHome() { controllers.last?.addHomeTab() }
    @objc private func previewColors() {
        guard let workspace = controllers.last else { return }
        let pane = workspace.layout.activePane
        for (name, scheme) in [("黑底连接 · 离线预览", TerminalColorScheme.dark), ("浅色连接 · 离线预览", .light)] {
            workspace.open(ConnectionProfile(name: name, host: "example.invalid", username: "demo", terminalColorScheme: scheme), startImmediately: false)
            workspace.selected?.terminal.feed(text: "DOCKLARK · OFFLINE UI TEST\r\n\r\n\(name)\r\n\u{1b}[32mANSI green\u{1b}[0m  \u{1b}[36m中文输出\u{1b}[0m\r\n$ ")
        }
        if let id = workspace.selected?.id { _ = SessionMoveCoordinator.shared.move(id, from: workspace, to: workspace, pane: pane, edge: .right) }
    }
    @objc private func previewUpload() { previewTransfer(upload: true) }
    @objc private func previewDownload() { previewTransfer(upload: false) }
    private func previewTransfer(upload: Bool) {
        let controller = TransferWindowController(sessionName: { "离线界面预览" })
        var state = TransferPresentation(); state.consume(.started(upload: upload), at: 0)
        state.beginFile(name: upload ? "update-package.tar.gz" : "server-logs.tar.gz", size: 240_000_000, at: 0)
        state.localDirectory = FileManager.default.temporaryDirectory
        state.consume(.progress(name: state.filename, bytes: 72_000_000, total: 240_000_000), at: 4)
        controller.onCancel = { [weak controller] in
            guard confirm("取消离线传输预览？", "真实传输中确认此操作会断开对应 SSH 会话。", accept: "取消并断开") else { return false }
            state.cancel(); controller?.update(state); return true
        }
        transfers.append(controller); controller.update(state, ownerWindow: controllers.last?.window)
    }
    private func makeWindow() -> SessionWindowController {
        let window = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false))
        window.onCreateDetachedWindow = { [weak self] in self?.makeWindow() }
        window.onNewWindow = { [weak self] in _ = self?.makeWindow() }
        window.onClosed = { [weak self, weak window] in self?.controllers.removeAll { $0 === window } }
        controllers.append(window); window.showWindow(nil); window.window?.makeKeyAndOrderFront(nil)
        return window
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
private final class OfflineSFTPSession: SFTPBrowserSession {
    let id = UUID(), inputGeneration = UUID()
    let canOpenSFTP = false
    let endpointLabel = "离线界面预览"
    let sftpEndpoint: SFTPEndpoint? = nil
    let auxiliaryUnavailableReason: String? = "离线界面预览"
}
#endif
