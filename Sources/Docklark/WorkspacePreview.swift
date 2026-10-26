#if DEBUG
import AppKit
import SessionCore

/// Isolated developer UI fixture. Enabled only by a separately stamped Debug preview bundle.
/// Debug fixtures use separate catalogs. Only the explicitly stamped live validation
/// bundle permits connections; the release executable has no preview entry point.
@MainActor
enum WorkspacePreview {
    static func runLiveValidation(_ application: NSApplication) {
        let directory = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("validation-data")
        let delegate = ApplicationDelegate(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            recents: RecentConnectionsStore(persists: false))
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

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
    private var textEditor: SFTPTextEditorController?
    private var managers: [CatalogManagerController] = []
    private weak var activityTarget: SSHSession?
    private var activityTimer: Timer?
    private var glassBackdrop: NSWindow?
    private lazy var workspaceMenus = WorkspaceMenuController(appearance: appearance, store: store,
        windows: { [weak self] in self?.controllers ?? [] }, newWindow: { [weak self] in _ = self?.makeWindow() },
        manageConnections: { [weak self] in self?.showManager(.connections) },
        manageCommands: { [weak self] in self?.showManager(.commands) }, showHelp: {}, showAbout: {})
    init(store: CatalogStore) { self.store = store }
    isolated deinit { activityTimer?.invalidate() }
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
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkActivityPreview") as? Bool == true {
            for (key, action, shortcut) in [("workspace_preview.background_output", #selector(previewBackgroundOutput), "4"),
                                             ("workspace_preview.terminal_traffic", #selector(previewTraffic), "5")] {
                let entry = appMenu.addItem(withTitle: L10n.text(key), action: action, keyEquivalent: shortcut); entry.target = self
            }
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkGlassPreview") as? Bool == true {
            let entry = appMenu.addItem(withTitle: "Export Blur Comparison…", action: #selector(exportGlassEvidence), keyEquivalent: "4")
            entry.target = self
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkCommandEditorPreview") as? Bool == true {
            let item = appMenu.addItem(withTitle: toolText("预览远端文本编辑器", "Preview remote text editor"), action: #selector(previewTextEditor), keyEquivalent: "4")
            item.target = self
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
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkActivityPreview") as? Bool == true {
            let window = makeWindow()
            var selected: UUID?
            for index in 0..<14 {
                let name = index == 0 ? "后台日志" : index == 1 ? "当前会话" : "服务器 \(index + 1)"
                window.open(ConnectionProfile(name: name, host: "server-\(index).example.invalid", username: "offline"), startImmediately: false)
                window.selected?.terminal.feed(text: "DOCKLARK · OFFLINE ACTIVITY PREVIEW\r\n\r\n\(name)\r\n$ tail -f application.log\r\n[INFO] server ready\r\n")
                if index == 0 { activityTarget = window.selected }
                if index == 1 { selected = window.selectedTabID }
            }
            if let selected { window.select(selected) }
            previewBackgroundOutput(); NSApp.activate(ignoringOtherApps: true); return
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkConnectionSidebarPreview") as? Bool == true {
            previewConnections(); NSApp.activate(ignoringOtherApps: true); return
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
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkCommandEditorPreview") as? Bool == true {
            let history = window.commandController.history, target = window.selected?.endpointLabel ?? "offline"
            history.record("systemctl status nginx", targets: [target], dangerous: false, allowed: true)
            history.record("journalctl -u nginx --since today", targets: [target], dangerous: false, allowed: true)
            history.record("df -h", targets: [target], dangerous: false, allowed: true)
            store.upsert(QuickCommand(name: "服务状态", text: "systemctl status nginx", mode: .preview))
            window.commandController.composer.replaceDraft(with: "sys"); window.focusComposer()
            NSApp.activate(ignoringOtherApps: true); return
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkOperationsPreview") as? Bool == true {
            installToolMetrics(window)
            let browser = SFTPBrowserWindowController(session: sftpSession); sftpBrowser = browser
            let downloads = store.file.url.deletingLastPathComponent().appendingPathComponent("preview-downloads")
            try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            try? Data("DOCKLARK OFFLINE PREVIEW\n".utf8).write(to: downloads.appendingPathComponent("server-logs(1).tar.gz"))
            browser.showOfflinePreview(downloadDirectory: downloads); window.toolPanels.installOfflineBrowser(browser)
            window.toolPanels.applyPreset(.operations); window.window?.makeKeyAndOrderFront(nil)
            window.toolPanels.toggleConnectionSidebar()
            NSApp.activate(ignoringOtherApps: true); return
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkToolsPreview") as? Bool == true {
            installToolMetrics(window)
            ToolCenterCoordinator.shared.show(store: store, workspace: window)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkGlassPreview") as? Bool == true,
           let foreground = window.window {
            glassBackdrop = WorkspaceGlassPreview.install(behind: foreground)
            WindowOpacitySettings.shared.set(enabled: true, percent: 60, blurEnabled: true, blurPercent: 90)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    private func previewConnections() {
        let production = toolText("正式环境", "Production"), testing = toolText("测试环境", "Testing")
        let database = production + "/" + toolText("数据库", "Databases")
        for (index, name) in [toolText("内网编译机", "Build server"), "2.130", toolText("日志服务", "Logs"),
                              toolText("数据库主节点", "Database primary"), toolText("很长的连接名称用于检查单行省略和完整提示", "A long connection name for truncation and tooltip checks"),
                              toolText("测试后台", "Test backend")].enumerated() {
            let group = index < 3 ? production : index == 3 ? database : testing
            let profile = ConnectionProfile(name: name, host: "server-\(index).example.invalid", port: index == 3 ? 2222 : 22,
                username: "demo", group: group, favorite: index < 2,
                notes: toolText("离线界面预览\n配置说明可复制；不会建立 SSH 连接。", "Offline UI preview\nNotes are selectable. No SSH connections are started."))
            store.upsert(profile)
        }
        store.modify {
            try $0.addConnectionFolder(testing + "/" + toolText("空目录", "Empty folder"))
            try $0.setConnectionFolderColor(0x64B5F6, for: production)
            try $0.setConnectionFolderColor(0x81C784, for: testing)
        }
        let window = makeWindow()
        for profile in store.value.connections.prefix(2) {
            window.open(profile, startImmediately: false)
            window.selected?.terminal.feed(text: "DOCKLARK · OFFLINE CONNECTION SIDEBAR PREVIEW\r\n\r\n\(profile.name)\r\nNo SSH connection is started.\r\n")
        }
        window.toolPanels.toggleConnectionSidebar()
    }
    private func installToolMetrics(_ workspace: SessionWindowController) {
        for (index, session) in workspace.sessions.enumerated() {
            let fixture = """
            DOCKLARK_METRICS_V1
            host demo-linux-\(index)
            cpu 100 0 30 800 20 0 0 0
            btime 1700000000
            MemTotal: 16777216 kB
            MemAvailable: \(10000000 - index * 1400000) kB
            SwapTotal: 0 kB
            SwapFree: 0 kB
            load 0.15 0.20 0.25
            uptime 1234567
            cores 4
            DOCKLARK_METRICS_END
            DOCKLARK_EXT_V1
            net	eth0	268435456	134217728	2
            route	eth0
            addr	eth0	192.0.2.\(index + 1)/24
            fs	/dev/nvme0n1p1	1073741824	214748364	\(70 + index * 7)	43	/
            temperature	\(35 + index * 5)
            DOCKLARK_EXT_END
            """
            guard let sample = try? RemoteMetricsSample.parse(Data(fixture.utf8)) else { continue }
            var p = ResourceMonitorPresentation(); p.sample = sample; p.cpuPercent = Double(20 + index * 15); p.updatedAt = Date(); p.filesystemUpdatedAt = Date()
            p.message = "OFFLINE · Synthetic preview metrics"; p.cpuBreakdown = [12, 7, 1]; p.perCorePercent = ["cpu0": 28, "cpu1": 14, "cpu2": 33, "cpu3": 9]
            p.networkRates = ["eth0": .init(received: Double(220000 * (index + 1)), sent: Double(60000 * (index + 1)))]
            p.blockRates = ["nvme0n1": .init(received: 1843200, sent: 819200)]
            let now = Date()
            for second in stride(from: -900, through: 0, by: 5) {
                let phase = Double(second) / 75, receive = max(0, (220000 + sin(phase) * 120000) * Double(index + 1))
                let point = MetricsHistoryPoint(date: now.addingTimeInterval(Double(second)), cpu: Double(20 + index * 15) + sin(phase) * 12, memory: sample.memoryPercent, received: receive, sent: (60000 + sin(phase) * 40000) * Double(index + 1))
                p.history.append(point)
            }
            p.networkHistory["eth0"] = p.history
            SessionMonitoringService.shared.installOfflinePresentation(p, session: session)
            let processes = "100\\tboot1\\tdemo\\t12.1\\t512000\\tjava\\n101\\tboot2\\tdemo\\t8.2\\t32000\\tpython\\n102\\tboot3\\tdemo\\t2.0\\t12000\\tsshd\\n103\\tboot4\\tdemo\\t1.0\\t5000\\tnginx\\n104\\tboot5\\tdemo\\t0.2\\t2000\\tzsh\\n"
                .replacingOccurrences(of: "\\t", with: "\t").replacingOccurrences(of: "\\n", with: "\n")
            if let entries = try? RemoteProcessEntry.parse(Data(processes.utf8)) { ProcessSnapshotService.shared.installOffline(entries, session: session) }
        }
    }
    @objc private func newHome() { controllers.last?.addHomeTab() }
    @objc private func previewTextEditor() {
        guard let endpoint = try? SFTPEndpoint(generation: UUID(), socketPath: SSHControlPath.sessionDirectoryPath() + "/master", host: "preview.invalid", port: 22, username: "demo") else { return }
        let contents = "# OFFLINE · 编辑预览，不连接服务器\nserver {\n    listen 8080;\n    server_name demo.local;\n\n    location / {\n        root /srv/demo;\n        index index.html;\n    }\n}\n"
        let snapshot = SFTPTextSnapshot(path: "/srv/demo/nginx.conf", attributes: .init(size: UInt64(contents.utf8.count), permissions: 0o100640), data: Data(contents.utf8), atomicSave: true)
        let editor = SFTPTextEditorController(endpoint: endpoint, path: snapshot.path, initialSnapshot: snapshot, isCurrent: { true })
        editor.approveSave = { difference, path in _ = confirmTextSave(difference, path: "OFFLINE · " + path); return false }
        editor.window?.title = "OFFLINE · nginx.conf · Docklark"
        editor.status.stringValue = toolText("离线预览：保存仅展示差异，不写入远端。", "Offline preview: Save shows the diff without writing remote data.")
        textEditor = editor; editor.presentRetained()
    }
    @objc private func exportGlassEvidence() {
        guard let foreground = controllers.last?.window, let glassBackdrop else { return }
        Task {
            do {
                let directory = try await WorkspaceGlassPreview.exportEvidence(foreground: foreground, backdrop: glassBackdrop, settings: .shared)
                message("Blur Comparison Saved", directory.path)
            } catch {
                message("Blur Comparison", error.localizedDescription)
            }
        }
    }
    @objc private func previewBackgroundOutput() {
        activityTarget?.receivePreviewOutput("[INFO] background terminal received new output\r\n")
    }
    @objc private func previewTraffic() {
        guard let session = controllers.first(where: { $0.window === NSApp.keyWindow })?.selected ?? controllers.last?.selected else { return }
        activityTimer?.invalidate()
        let generation = session.inputGeneration, deadline = ProcessInfo.processInfo.systemUptime + 1.5
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self, weak session] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let session, session.inputGeneration == generation, session.state != .closed,
                      ProcessInfo.processInfo.systemUptime < deadline else { self.activityTimer?.invalidate(); self.activityTimer = nil; return }
                session.activity.recordSent(generation: generation); session.activity.recordReceived(generation: generation)
            }
        }
        activityTimer = timer; RunLoop.main.add(timer, forMode: .common)
    }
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
        guard SFTPTextEditorController.confirmApplicationTermination() else { return .terminateCancel }
        return ApplicationRelaunch.shared.prepareForTermination() ? .terminateNow : .terminateCancel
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
