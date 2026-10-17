#if DEBUG
import AppKit
import SessionCore

/// Isolated developer UI fixture. Enabled only by a separately stamped Debug preview bundle.
/// Never opens a real catalog or starts SSH; the release executable has no preview entry point.
@MainActor
enum WorkspacePreview {
    /// Stable, separate application identity and catalog allow real relaunch acceptance.
    static func runOnboarding(_ application: NSApplication) {
        let directory = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("onboarding-data")
        let delegate = ApplicationDelegate(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            recents: RecentConnectionsStore(persists: false), allowsConnections: false)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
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
    private let languageSettings = LanguageSettings()
    private var transfers: [TransferWindowController] = []
    private let sftpSession = OfflineSFTPSession()
    private var sftpBrowser: SFTPBrowserWindowController?
    private var managers: [CatalogManagerController] = []
    private lazy var workspaceMenus = WorkspaceMenuController(appearance: appearance, store: store,
        windows: { [weak self] in self?.controllers ?? [] }, newWindow: { [weak self] in _ = self?.makeWindow() },
        manageConnections: { [weak self] in self?.showManager(.connections) },
        manageCommands: { [weak self] in self?.showManager(.commands) }, showHelp: {}, showAbout: {})
    init(store: CatalogStore) { self.store = store }
    func applicationDidFinishLaunching(_ notification: Notification) {
        TerminalColorSettings.shared.configure(store: store)
        let menu = NSMenu(), item = NSMenuItem()
        let appMenu = NSMenu(); item.submenu = appMenu; menu.addItem(item)
        appMenu.addItem(languageSettings.makeMenuItem())
        let theme = NSMenuItem(title: L10n.text("common.appearance"), action: nil, keyEquivalent: "")
        theme.submenu = appearance.makeMenu(); appMenu.addItem(theme)
        let terminalTheme = NSMenuItem(title: L10n.text("common.terminal_color_scheme"), action: nil, keyEquivalent: "")
        terminalTheme.submenu = TerminalColorSettings.shared.makeMenu(); appMenu.addItem(terminalTheme)
        appMenu.addItem(WindowOpacitySettings.shared.makeMenuItem())
        for (title, action, key) in [(L10n.text("common.new_tab"), #selector(newHome), "t"), (L10n.text("workspace_preview.preview_terminal_colors"), #selector(previewColors), "1"),
                                     (L10n.text("workspace_preview.preview_upload_window"), #selector(previewUpload), "2"), (L10n.text("workspace_preview.preview_download_window"), #selector(previewDownload), "3")] {
            let entry = appMenu.addItem(withTitle: title, action: action, keyEquivalent: key); entry.target = self
        }
        appMenu.addItem(withTitle: L10n.text("workspace_preview.quit_offline_preview"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu; appearance.apply(.dark)
        for section in [WorkspaceMenuSection.view, .tabs, .tools] {
            let entry = NSMenuItem(title: section.title, action: nil, keyEquivalent: "")
            entry.submenu = workspaceMenus.makeMenu(section, scope: WorkspaceMenuScope(system: true)); menu.addItem(entry)
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkSFTPPreview") as? Bool == true {
            appearance.apply(.light)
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
        for (index, name) in ["设备", "日志", "SN", "VNC", "磁盘", "进程", "SSH", "网络", "负载", "内存", "服务", "配置", "版本", "目录", "容器", "编译", "状态", "时间", "用户", "清理"].enumerated() {
            store.upsert(QuickCommand(name: name, text: "echo offline-preview-\(index)"))
        }
        for (index, name) in ["开发服务器", "日志监控", "数据库", "备用连接"].enumerated() {
            var profile = ConnectionProfile(name: name, host: "server-\(index).example.invalid", username: "offline",
                tabColorRGB: [0xFFB74D, 0x81C784, 0x64B5F6, 0xBA68C8][index])
            profile.favorite = true; store.upsert(profile)
            window.open(profile, startImmediately: false)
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
        for (name, scheme) in [(L10n.text("workspace_preview.dark_connection_offline_preview"), TerminalColorScheme.dark), (L10n.text("workspace_preview.light_connection_offline_preview"), .light)] {
            workspace.open(ConnectionProfile(name: name, host: "example.invalid", username: "demo", terminalColorScheme: scheme), startImmediately: false)
            workspace.selected?.terminal.feed(text: "DOCKLARK · OFFLINE UI TEST\r\n\r\n\(name)\r\n\u{1b}[32mANSI green\u{1b}[0m  \u{1b}[36m中文输出\u{1b}[0m\r\n$ ")
        }
        if let id = workspace.selected?.id { _ = SessionMoveCoordinator.shared.move(id, from: workspace, to: workspace, pane: pane, edge: .right) }
    }
    @objc private func previewUpload() { previewTransfer(upload: true) }
    @objc private func previewDownload() { previewTransfer(upload: false) }
    private func previewTransfer(upload: Bool) {
        let controller = TransferWindowController(sessionName: { L10n.text("workspace_preview.offline_preview") })
        var state = TransferPresentation(); state.consume(.started(upload: upload), at: 0)
        state.beginFile(name: upload ? "update-package.tar.gz" : "server-logs.tar.gz", size: 240_000_000, at: 0)
        state.localDirectory = FileManager.default.temporaryDirectory
        state.consume(.progress(name: state.filename, bytes: 72_000_000, total: 240_000_000), at: 4)
        controller.onCancel = { [weak controller] in
            guard confirm(L10n.text("workspace_preview.cancel_offline_transfer_preview"), L10n.text("workspace_preview.canceling_a_real_transfer_disconnects_its_ssh_session"), accept: L10n.text("common.cancel_disconnect")) else { return false }
            state.cancel(); controller?.update(state); return true
        }
        transfers.append(controller); controller.update(state, ownerWindow: controllers.last?.window)
    }
    private func makeWindow() -> SessionWindowController {
        let window = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false))
        // Native automation may deliver pointer events without activating this isolated preview.
        window.window?.allowsToolTipsWhenApplicationIsInactive = true
        window.onCreateDetachedWindow = { [weak self] in self?.makeWindow() }
        window.onNewWindow = { [weak self] in _ = self?.makeWindow() }
        window.onManageConnections = { [weak self] in self?.showManager(.connections) }
        window.onManageCommands = { [weak self] in self?.showManager(.commands) }
        window.onClosed = { [weak self, weak window] in self?.controllers.removeAll { $0 === window } }
        window.installCommandToolbar(menus: workspaceMenus)
        controllers.append(window); window.showWindow(nil); window.window?.makeKeyAndOrderFront(nil)
        return window
    }
    private func showManager(_ kind: CatalogManagerController.Kind) {
        let controller = CatalogManagerController(kind: kind, store: store)
        managers.append(controller); controller.reload(); controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        ApplicationRelaunch.shared.prepareForTermination() ? .terminateNow : .terminateCancel
    }
}

@MainActor
private final class OfflineSFTPSession: SFTPBrowserSession {
    let id = UUID(), inputGeneration = UUID()
    let canOpenSFTP = false
    let endpointLabel = L10n.text("workspace_preview.offline_preview")
    let sftpEndpoint: SFTPEndpoint? = nil
    let auxiliaryUnavailableReason: String? = L10n.text("workspace_preview.offline_preview")
}
#endif
