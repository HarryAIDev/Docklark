import AppKit
import SessionCore

@MainActor
protocol SFTPBrowserSession: AnyObject {
    var id: UUID { get }
    var inputGeneration: UUID { get }
    var canOpenSFTP: Bool { get }
    var endpointLabel: String { get }
    var sftpEndpoint: SFTPEndpoint? { get }
    var auxiliaryUnavailableReason: String? { get }
}

extension SSHSession: SFTPBrowserSession {
    var sftpEndpoint: SFTPEndpoint? {
        guard canOpenSFTP else { return nil }
        do {
            let target = try prepareConnectionChannel().target
            let endpoint = try SFTPEndpoint(generation: target.generation, socketPath: target.socketPath,
                                            host: target.host, port: target.port, username: target.username)
            RuntimeLog.shared.debug("ssh", "sftp_endpoint_resolved", fields: ["tab": id.uuidString,
                "generation": inputGeneration.uuidString, "socket_path": target.socketPath])
            return endpoint
        } catch {
            RuntimeLog.shared.record(.error, "ssh", "sftp_endpoint_failed",
                fields: RuntimeLog.detailedErrorFields(error).merging(["tab": id.uuidString,
                    "generation": inputGeneration.uuidString]) { _, new in new })
            return nil
        }
    }
}

@MainActor
final class SFTPBrowserCoordinator {
    static let shared = SFTPBrowserCoordinator()
    private var windows: [UUID: SFTPBrowserWindowController] = [:]
    func verifiedDirectory(for session: SSHSession) -> SFTPRemotePath? {
        guard let browser = windows[session.id], browser.generation == session.inputGeneration else { return nil }
        return browser.verifiedDirectory
    }
    func openTerminalDirectory(_ session: SSHSession) {
        guard session.canOpenSFTP, let url = session.shellIntegration.directory else { return }
        let ticket = session.inputGeneration
        guard confirm(L10n.text("terminal_improvements.sftp_directory"),
            L10n.text("terminal_improvements.sftp_directory_confirm", session.endpointLabel, url.host ?? "", url.path),
            accept: L10n.text("terminal_improvements.same_host")), session.inputGeneration == ticket else { return }
        open(session)
        windows[session.id]?.navigateToTerminalDirectory(url.path)
    }
    func browser(for session: any SFTPBrowserSession) -> SFTPBrowserWindowController? {
        guard session.canOpenSFTP else { return nil }
        if let current = windows[session.id], current.generation == session.inputGeneration, current.isAvailable { return current }
        windows[session.id]?.window?.close()
        let controller = SFTPBrowserWindowController(session: session), id = session.id
        controller.onClosed = { [weak self, weak controller] in
            if self?.windows[id] === controller { self?.windows.removeValue(forKey: id) }
        }
        windows[id] = controller; return controller
    }
    func open(_ session: any SFTPBrowserSession) {
        guard let browser = browser(for: session) else {
            message(L10n.text("sftp_browser_window_controller.sftp_unavailable_for_this_tab"), session.auxiliaryUnavailableReason ?? "SFTP unavailable"); return
        }
        browser.restoreWindow(); browser.present()
    }
    func refresh(_ sessionID: UUID?) {
        guard let sessionID else { return }; windows[sessionID]?.refreshAfterTransfer()
    }
    func openTransfer(_ id: UUID) {
        if SFTPCrossHostController.shared.contains(id) { SFTPCrossHostController.shared.presentTransfers(); return }
        guard let browser = windows.values.first(where: { $0.containsTransfer(id) }) else { return }
        browser.restoreWindow(); browser.present()
    }
    func transferRows() -> [(key: String, values: [String])] {
        windows.values.flatMap { $0.transferRows } + SFTPCrossHostController.shared.transferRows
    }

}

private typealias SFTPBrowserRequest = SFTPTransferRequest
enum SFTPBrowserJobState: String, Sendable {
    case waiting = "等待", running = "传输中", completed = "完成", failed = "失败", cancelled = "已取消"
    var isActive: Bool { self == .waiting || self == .running }
    var title: String {
        switch self {
        case .waiting: L10n.text("sftp.job.waiting")
        case .running: L10n.text("sftp.job.running")
        case .completed: L10n.text("sftp.job.completed")
        case .failed: L10n.text("sftp.job.failed")
        case .cancelled: L10n.text("sftp.job.cancelled")
        }
    }
}
private struct SFTPBrowserJob: Sendable {
    let id = UUID()
    let request: SFTPBrowserRequest
    let cancellation = SFTPCancellation()
    var state: SFTPBrowserJobState = .waiting
    var progress: SFTPProgress?
    var timing = SFTPTransferTiming()
    var detail = ""
    var cleanupWarnings: [String] = []
    var nameConversions: [SFTPNameConversion] = []
    func averageSpeed(at now: TimeInterval) -> UInt64? {
        guard state != .waiting, let progress,
              state == .running || state == .completed || progress.completedBytes > 0 else { return nil }
        return timing.bytesPerSecond(bytes: progress.completedBytes, at: now)
    }
}
private enum SFTPBrowserMutation: Sendable {
    case create(String), createFile(String), rename(SFTPName, String), remove([SFTPEntry])
    var diagnosticKind: String { switch self { case .create: "create_directory"; case .createFile: "create_file"; case .rename: "rename"; case .remove: "remove" } }
    func run(remote: Bool, directory: SFTPRemotePath, client: SFTPClient?, cancellation: SFTPCancellation) throws {
        try cancellation.check()
        guard remote == (client != nil) else { throw SFTPError.invalidTarget }
        let local = remote ? nil : URL(fileURLWithPath: try directory.localString(), isDirectory: true)
        switch self {
        case .create(let name):
            if let client { try client.makeDirectory(SFTPPath.join(directory, name)) }
            else { try SFTPLocalBrowser.makeDirectory(name, in: local!) }
        case .createFile(let name):
            guard let client else { throw SFTPError.invalidTarget }
            try client.createEmptyFile(directory.appending(SFTPName(name)))
        case .rename(let old, let new):
            if let client { try client.rename(SFTPPath.join(directory, old), to: SFTPPath.join(directory, new)) }
            else { try SFTPLocalBrowser.rename(try old.localString(), to: new, in: local!) }
        case .remove(let entries):
            for entry in entries {
                try cancellation.check()
                if let client { try client.remove(directory.appending(entry.rawName), isDirectory: entry.attributes.kind == .directory) }
                else { try SFTPLocalBrowser.remove(entry.name, isDirectory: entry.attributes.kind == .directory, in: local!) }
            }
        }
    }
}

/// The window is pinned to one session generation. Switching tabs does not retarget it;
/// disconnecting/reconnecting the originating session invalidates every pending operation.
@MainActor
final class SFTPBrowserWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let generation: UUID
    private let followPath = NSButton(checkboxWithTitle: toolText("跟随终端目录", "Follow terminal directory"), target: nil, action: nil)
    private var confirmedOSCHost: String?
    private var followedPath: String?
    private var pendingFollowPath: String?
    private var followFailure: (path: String, message: String)?
    private var followHostChanged = false
    private var manuallyBrowsed = false
    private var followButtons: [NSButton] = []
    private(set) var followStatus = DirectoryFollowStatus.disabled
    private(set) var followDetail = ""
    var terminalDirectoryProvider: (() -> URL?)?
    var approveDirectoryFollow: ((String, URL) -> Bool)?
    private var compactRows: [NSView] = []
    private var splitMinimumHeight: NSLayoutConstraint?
    private var browserRoot: NSStackView?
    private var regularHeader: NSView?
    private var compactHeader: NSStackView?
    private var compactFooter: NSStackView?
    private let compactSummary = NSTextField(labelWithString: "")
    private var destinationButton: ActionButton?
    private var localToggle: ActionButton?
    private var queueToggle: ActionButton?
    private var compactUpload: ActionButton?
    private var compactHiddenItem: NSMenuItem?
    private var compactFollowItem: NSMenuItem?
    private var rootPadding: [NSLayoutConstraint] = []
    private var rowWidths: [(NSView, NSLayoutConstraint)] = []
    private var queueHeightConstraint: NSLayoutConstraint?
    private(set) var compactQueueExpanded = false
    private(set) var compactLocalVisible = false
    var onRequestSeparateWindow: (() -> Void)?
    var onRequestHide: (() -> Void)?
    private(set) var isEmbedded = false
    private var detachedWindowFrame: NSRect?
    var onDetach: (() -> Void)?
    private let textEditors = NSHashTable<SFTPTextEditorController>.weakObjects()
    private var directoryTree: SFTPDirectoryTreeController?
    func containsTransfer(_ id: UUID) -> Bool { jobs.contains { $0.id == id } }
    var transferRows: [(key: String, values: [String])] {
        jobs.map { ($0.id.uuidString, [entryLabel, $0.request.name, $0.state.title + " · " + ($0.progress.map { String(format: "%.1f%%", $0.totalBytes == 0 ? 0 : 100 * Double($0.completedBytes) / Double($0.totalBytes)) } ?? "—") + " · " + MetricFormat.rate($0.averageSpeed(at: ProcessInfo.processInfo.systemUptime).map(Double.init)) + " · " + $0.detail]) }
    }
    func embed(in host: NSView, onDetach: @escaping () -> Void) {
        if !isEmbedded { detachedWindowFrame = window?.frame }
        if isEmbedded { self.onDetach?() }
        self.onDetach = onDetach; isEmbedded = true
        window?.orderOut(nil); let content = contentController.view
        window?.contentViewController = nil; content.removeFromSuperview(); pin(content, to: host)
        applyPresentation()
        present(activate: false)
    }
    func restoreWindow() {
        guard isEmbedded else { return }
        isEmbedded = false; let detached = onDetach; onDetach = nil; detached?()
        contentController.view.removeFromSuperview(); window?.contentViewController = contentController
        applyPresentation()
        if let frame = detachedWindowFrame { window?.setFrame(frame, display: false) }
        detachedWindowFrame = nil
    }
    func showPresentationNotice(_ text: String) { banner.stringValue = text; banner.toolTip = text }
    func setCompactLocalVisible(_ visible: Bool) { compactLocalVisible = visible; applyPresentation() }
    func setCompactQueueExpanded(_ expanded: Bool) { compactQueueExpanded = expanded; applyPresentation() }
    private func applyPresentation() {
        regularHeader?.isHidden = isEmbedded
        compactHeader?.isHidden = !isEmbedded; compactFooter?.isHidden = !isEmbedded
        let queueOnly = isEmbedded && compactQueueExpanded
        fileSplit.view.isHidden = queueOnly
        for row in compactRows { row.isHidden = isEmbedded && !queueOnly }
        if queueOnly { compactRows.first?.isHidden = true }
        for (row, width) in rowWidths { width.isActive = !row.isHidden }
        queueHeightConstraint?.isActive = !isEmbedded || queueOnly
        splitMinimumHeight?.isActive = !queueOnly
        splitMinimumHeight?.constant = isEmbedded ? 150 : 310
        rootPadding.forEach { $0.constant = isEmbedded ? 4 : 12 }
        browserRoot?.spacing = isEmbedded ? 2 : 8
        localPane.setCompact(isEmbedded); remotePane.setCompact(isEmbedded)
        if let localSplitItem {
            let attached = fileSplit.splitViewItems.contains { $0 === localSplitItem }
            if isEmbedded && !compactLocalVisible {
                if attached { fileSplit.removeSplitViewItem(localSplitItem) }
            } else if !attached { fileSplit.insertSplitViewItem(localSplitItem, at: 0) }
        }
        fileSplit.splitViewItems.forEach { $0.minimumThickness = isEmbedded ? 300 : 450 }
        localToggle?.title = compactLocalVisible ? toolText("收起本地", "Hide local") : toolText("本地", "Local")
        queueToggle?.title = compactQueueExpanded ? toolText("返回文件", "Back to files") : toolText("任务详情", "Transfers")
        updateCompactSummary()
    }
    private func updateCompactSummary() {
        destinationButton?.title = toolText("下载到：", "Download to: ") + localPane.directory
        destinationButton?.toolTip = localPane.directory
        compactSummary.stringValue = queueSummary.stringValue
        compactSummary.toolTip = queueSummary.stringValue + "\n" + detail.stringValue
    }
    private func chooseDownloadDirectory() {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.directoryURL = URL(fileURLWithPath: localPane.directory, isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url, isAvailable else { return }
        navigate(remote: false, path: url.path)
    }
    private let entryLabel: String
    private(set) var endpoint: SFTPEndpoint?
    private(set) var connectionError: String?
    private weak var session: (any SFTPBrowserSession)?
    let localPane: SFTPFilePane
    let remotePane: SFTPFilePane
    private let contentController = NSViewController()
    private let fileSplit = NSSplitViewController()
    private var localSplitItem: NSSplitViewItem?
    private let queue = SFTPFileTable()
    var revealTransferFile: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var openTransferDirectory: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var transferPasteboard: NSPasteboard = .general
    private let banner = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let queueSummary = NSTextField(labelWithString: "")
    private let queueEmpty = NSStackView()
    private var cancelButton: NSButton?
    private var retryButton: NSButton?
    private var clearButton: NSButton?
    private var refreshButton: NSButton?
    private var jobs: [SFTPBrowserJob] = []
    private var selectedJobIDs = Set<UUID>()
    private var updatingQueue = false
    private var listingTokens: [Bool: (UUID, SFTPCancellation)] = [:]
    private var mutationToken: SFTPCancellation?
    private var monitorTimer: Timer?
    private let defaults: UserDefaults
    private(set) var maxConcurrentFiles: Int
    let concurrencyButton = WorkspaceHoverPopUpButton(frame: .zero, pullsDown: false)
    private var scheduler: SFTPTransferScheduler?
    private var submittedJobs = Set<UUID>()
    private var activity = SFTPTransferActivity()
    private var queueRefreshScheduled = false
    private var valid = true
    private var closed = false
    private var presented = false
    private var preparingInitialListing = false
    private var initialRemotePath = "."
    private var remoteReady = false
    private var localReady = false
    var verifiedDirectory: SFTPRemotePath? { isAvailable && remoteReady ? remotePane.location : nil }
    var onClosed: (() -> Void)?
    var isAvailable: Bool {
        valid && !closed && session?.canOpenSFTP == true && session?.inputGeneration == generation
    }
    private var hasActiveJobs: Bool { jobs.contains { $0.state == .running || $0.state == .waiting } }

    init(session: any SFTPBrowserSession, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.integer(forKey: "Docklark.SFTP.MaxConcurrentFiles")
        maxConcurrentFiles = (1...5).contains(stored) ? stored : 3
        self.session = session; generation = session.inputGeneration; entryLabel = session.endpointLabel
        if let ssh = session as? SSHSession { terminalDirectoryProvider = { [weak ssh] in ssh?.shellIntegration.directory } }
        let identity = UUID(), shortcuts = SFTPDirectoryShortcutsStore(defaults: defaults)
        localPane = SFTPFilePane(remote: false, path: NSHomeDirectory(), dragIdentity: identity, shortcutsStore: shortcuts)
        remotePane = SFTPFilePane(remote: true, path: ".", dragIdentity: identity, shortcutsStore: shortcuts)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.text("sftp_browser_window_controller.file_transfer_docklark", "\(entryLabel)"); window.minSize = NSSize(width: 980, height: 620)
        window.isReleasedWhenClosed = false; window.delegate = self; window.tabbingMode = .disallowed
        contentController.view = ToolPanelSurface(frame: NSRect(x: 0, y: 0, width: 1180, height: 740))
        window.contentViewController = contentController
        build(); bind(localPane); bind(remotePane); updateBrowserControls(); updateFollowPresentation(); window.center()
        window.initialFirstResponder = localPane.table
    }
    required init?(coder: NSCoder) { fatalError("Use init(session:)") }
    func navigateToTerminalDirectory(_ path: String) {
        guard isAvailable, !hasActiveJobs, (try? SFTPPath.validate(path)) != nil else { return }
        initialRemotePath = path
        // present() defers endpoint setup until after the first paint. Carry
        // the explicit destination into that task instead of racing its HOME listing.
        guard presented, !preparingInitialListing else { return }
        // Normal listing validation and generation checks still apply.
        navigate(remote: true, path: path)
    }
    #if DEBUG
    /// Read-only fixture for composited screenshots. No endpoint, timer or scheduler.
    func showOfflinePreview(downloadDirectory: URL? = nil) {
        presented = true
        let downloadPath = downloadDirectory?.path ?? "/Users/demo/Desktop"
        let entries = [SFTPEntry(name: "发布包", attributes: .init(permissions: 0o40700)),
            SFTPEntry(name: "server-logs.tar.gz", attributes: .init(size: 240_000_000, permissions: 0o100600)),
            SFTPEntry(name: "release.zip", attributes: .init(size: 180_000_000, permissions: 0o100600)),
            SFTPEntry(name: "配置备份.tar", attributes: .init(size: 96_000_000, permissions: 0o100600))]
        let shortcuts = SFTPDirectoryShortcutsStore(persists: false)
        for pane in [localPane, remotePane] {
            pane.shortcutsStore = shortcuts; pane.isSessionCurrent = { true }
            pane.onNavigatePath = nil
            pane.onNavigate = { [weak pane] path in
                guard let pane else { return }
                let home = pane.remote ? "/home/demo" : "/Users/demo"
                let isHome = path.isEmpty || path == "." || (!pane.remote && path == NSHomeDirectory())
                pane.show(path: isHome ? home : path, entries: entries, isHome: isHome)
            }
        }
        refreshButton?.isEnabled = false
        remotePane.directoryScope = .remote(host: "preview.invalid", port: 22, username: "demo")
        localPane.localLocations = {
            [SFTPDirectoryLocation(title: L10n.text("sftp.locations.computer"), path: "/Volumes", icon: .computer),
             SFTPDirectoryLocation(title: "Macintosh HD", path: "/", icon: .volume),
             SFTPDirectoryLocation(title: L10n.text("sftp.locations.desktop"), path: "/Users/demo/Desktop", icon: .standardFolder(.desktopDirectory)),
             SFTPDirectoryLocation(title: L10n.text("sftp.locations.downloads"), path: "/Users/demo/Downloads", icon: .standardFolder(.downloadsDirectory)),
             SFTPDirectoryLocation(title: L10n.text("sftp.locations.documents"), path: "/Users/demo/Documents", icon: .standardFolder(.documentDirectory)),
             SFTPDirectoryLocation(title: L10n.text("sftp.locations.pictures"), path: "/Users/demo/Pictures", icon: .standardFolder(.picturesDirectory)),
             SFTPDirectoryLocation(title: L10n.text("sftp.locations.music"), path: "/Users/demo/Music", icon: .standardFolder(.musicDirectory)),
             SFTPDirectoryLocation(title: L10n.text("sftp.locations.movies"), path: "/Users/demo/Movies", icon: .standardFolder(.moviesDirectory)),
             SFTPDirectoryLocation(title: L10n.text("sftp_file_pane.home"), path: "/Users/demo", icon: .home)]
        }
        localPane.show(path: "/Users/demo/Downloads", entries: entries)
        localPane.show(path: "/Users/demo/Desktop", entries: entries)
        if downloadDirectory != nil { localPane.show(path: downloadPath, entries: entries) }
        remotePane.show(path: "/home/demo", entries: entries, isHome: true)
        remotePane.show(path: "/srv/releases", entries: entries)
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkOperationsPreview") as? Bool == true {
            remotePane.show(path: "/srv/releases", entries: entries + (1...10).map { SFTPEntry(name: "config-\($0).json", attributes: .init(size: 2048, permissions: 0o100644)) })
        }
        shortcuts.setFavorite("/Users/demo/Desktop", in: .local, saved: true)
        if let scope = remotePane.directoryScope {
            shortcuts.setFavorite("/srv/releases", in: scope, saved: true)
            shortcuts.setFavorite("/var/log", in: scope, saved: true)
        }
        localPane.transferAvailable = true; remotePane.transferAvailable = true
        localPane.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        remotePane.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        localPane.mayMutate = false; remotePane.mayMutate = false
        window?.title = L10n.text("sftp_browser_window_controller.file_transfer_offline_preview_docklark")
        banner.stringValue = L10n.text("sftp_browser_window_controller.offline_preview_with_sample_transfer_queue_data_no_server")
        maxConcurrentFiles = 3; concurrencyButton.selectItem(at: 2)
        for (index, entry) in entries.dropFirst().enumerated() {
            var job = SFTPBrowserJob(request: .download("/srv/releases/" + entry.name, URL(fileURLWithPath: downloadPath)))
            job.state = .running; job.timing.start(at: ProcessInfo.processInfo.systemUptime - 6)
            job.progress = SFTPProgress(completedBytes: UInt64(30_000_000 + index * 12_000_000), totalBytes: entry.attributes.size!,
                currentPath: "/srv/releases/" + entry.name, completedFiles: 0, totalFiles: 1)
            if index == 0 {
                let destination = URL(fileURLWithPath: downloadPath).appendingPathComponent("server-logs(1).tar.gz").path
                job.state = .completed; job.timing.finish(at: ProcessInfo.processInfo.systemUptime - 1)
                job.progress = SFTPProgress(completedBytes: entry.attributes.size!, totalBytes: entry.attributes.size!,
                    currentPath: destination, completedFiles: 1, totalFiles: 1, destinationPath: destination)
                job.detail = L10n.text("sftp_browser_window_controller.completed_saved_at", destination)
            }
            jobs.append(job)
        }
        jobs.append(SFTPBrowserJob(request: .download("/srv/releases/next-package.zip", URL(fileURLWithPath: downloadPath))))
        activity = .init(activeFiles: 2); updateQueue(); showWindow(nil); window?.makeKeyAndOrderFront(nil)
    }
    #endif
    func present(activate: Bool = true) {
        guard !closed else { return }
        if activate { showWindow(nil); window?.makeKeyAndOrderFront(nil) }
        guard !presented else { return }; presented = true
        // Paint the window before resolving metadata or starting a subsystem request.
        // Missing/failed channels remain retryable inside this window, not a modal gate.
        remotePane.busy = true; remotePane.mayMutate = false
        preparingInitialListing = true
        Task { @MainActor [weak self] in
            guard let self, self.isAvailable else { self?.checkSession(); return }
            self.preparingInitialListing = false
            self.navigate(remote: false, path: self.localPane.directory)
            self.connectRemote(path: SFTPRemotePath(self.initialRemotePath))
        }
        monitorTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSession(); self?.refreshDirectoryFollow() }
        }
        if let monitorTimer { RunLoop.main.add(monitorTimer, forMode: .common) }
    }
    private func build() {
        guard let content = window?.contentView else { return }
        let connectionInfo = L10n.text("sftp_browser_window_controller.ssh_endpoint_dedicated_sftp_channel_does_not_follow_cd", entryLabel)
        banner.stringValue = L10n.text("sftp.browser.connection", entryLabel)
        banner.font = .systemFont(ofSize: 12); banner.textColor = .secondaryLabelColor
        banner.maximumNumberOfLines = 2; banner.lineBreakMode = .byTruncatingMiddle; banner.toolTip = connectionInfo
        banner.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let info = ActionButton(L10n.text("sftp.browser.connection_info")) {
            message(L10n.text("sftp.browser.connection_info"), connectionInfo)
        }
        info.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: info.title)
        info.imagePosition = .imageOnly; info.isBordered = false; info.hoverFeedback.enabled = true
        info.toolTip = connectionInfo; info.setAccessibilityLabel(info.title)
        info.widthAnchor.constraint(equalToConstant: 26).isActive = true
        let hidden = NSButton(checkboxWithTitle: L10n.text("sftp_browser_window_controller.show_hidden_files"), target: self, action: #selector(toggleHidden(_:)))
        hidden.font = .systemFont(ofSize: 11)
        let refresh = ActionButton(L10n.text("sftp_browser_window_controller.refresh_both_panes")) { [weak self] in self?.refreshBoth() }
        refreshButton = refresh
        followPath.target = self; followPath.action = #selector(toggleFollow)
        let header = NSStackView(views: [banner, info, NSView(), makeFollowButton(), hidden, refresh]); header.spacing = 8
        regularHeader = header
        let compactHost = label(entryLabel, small: true)
        compactHost.lineBreakMode = .byTruncatingMiddle; compactHost.toolTip = connectionInfo
        compactHost.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let local = ActionButton(toolText("本地", "Local")) { [weak self] in
            guard let self else { return }; self.setCompactLocalVisible(!self.compactLocalVisible)
        }
        local.identifier = .init("Docklark.Files.Local"); localToggle = local
        let upload = ActionButton(toolText("上传…", "Upload…")) { [weak self] in self?.chooseUpload() }
        compactUpload = upload
        let separate = ActionButton(toolText("独立窗口", "Separate window")) { [weak self] in self?.onRequestSeparateWindow?() }
        separate.identifier = .init("Docklark.Files.Detach")
        let options = WorkspaceMenuButton(frame: .zero, pullsDown: true)
        options.isBordered = false; options.setAccessibilityLabel(toolText("文件选项", "File options"))
        let optionsMenu = NSMenu(); optionsMenu.addItem(withTitle: toolText("选项", "Options"), action: nil, keyEquivalent: "")
        let hiddenItem = ActionMenuItem(hidden.title) { [weak self, weak hidden] in
            guard let self, let hidden else { return }; hidden.state = hidden.state == .on ? .off : .on
            self.toggleHidden(hidden)
        }
        let followItem = ActionMenuItem(followPath.title) { [weak self] in
            guard let self else { return }; self.followPath.state = self.followPath.state == .on ? .off : .on; self.toggleFollow()
        }
        optionsMenu.addItem(hiddenItem); optionsMenu.addItem(followItem)
        compactHiddenItem = hiddenItem; compactFollowItem = followItem
        optionsMenu.addItem(ActionMenuItem(refresh.title) { [weak self] in self?.refreshBoth() })
        options.menu = optionsMenu
        let close = ActionButton("×") { [weak self] in self?.onRequestHide?() }
        close.setAccessibilityLabel(toolText("收起文件面板", "Hide file panel"))
        let compact = NSStackView(views: [compactHost, NSView(), makeFollowButton(), local, upload, options, separate, close]); compact.spacing = 6
        compact.heightAnchor.constraint(equalToConstant: 24).isActive = true; compactHeader = compact
        let destination = ActionButton("") { [weak self] in self?.chooseDownloadDirectory() }
        destinationButton = destination; destination.isBordered = false
        destination.font = .systemFont(ofSize: 11); destination.cell?.lineBreakMode = .byTruncatingMiddle
        destination.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        destination.setAccessibilityLabel(toolText("下载目标目录，可点击更换", "Download folder; click to change"))
        let expand = ActionButton(toolText("任务详情", "Transfers")) { [weak self] in
            guard let self else { return }; self.setCompactQueueExpanded(!self.compactQueueExpanded)
        }
        expand.identifier = .init("Docklark.Files.Queue"); queueToggle = expand
        compactSummary.font = .systemFont(ofSize: 11); compactSummary.lineBreakMode = .byTruncatingTail
        compactSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [destination, NSView(), compactSummary, expand]); footer.spacing = 6
        footer.heightAnchor.constraint(equalToConstant: 22).isActive = true; compactFooter = footer
        fileSplit.splitView.isVertical = true; fileSplit.splitView.dividerStyle = .thin
        for pane in [localPane, remotePane] {
            let controller = NSViewController(); controller.view = pane
            let item = NSSplitViewItem(viewController: controller); item.minimumThickness = 450; item.canCollapse = false
            if !pane.remote { localSplitItem = item }
            fileSplit.addSplitViewItem(item)
        }
        contentController.addChild(fileSplit)
        let split = fileSplit.view
        let cancel = ActionButton(L10n.text("sftp_browser_window_controller.cancel_selected")) { [weak self] in self?.cancelSelected() }
        let retry = ActionButton(L10n.text("sftp_browser_window_controller.retry_selected")) { [weak self] in self?.retrySelected() }
        let clear = ActionButton(L10n.text("sftp_browser_window_controller.clear_finished")) { [weak self] in
            self?.jobs.removeAll { $0.state != .running && $0.state != .waiting }; self?.updateQueue()
        }
        cancelButton = cancel; retryButton = retry; clearButton = clear
        concurrencyButton.addItems(withTitles: (1...5).map { L10n.text("sftp_browser_window_controller.concurrent_transfers", String($0)) })
        concurrencyButton.selectItem(at: maxConcurrentFiles - 1)
        concurrencyButton.controlSize = .small; concurrencyButton.font = .systemFont(ofSize: 11)
        concurrencyButton.hoverFeedback.enabled = false
        concurrencyButton.target = self; concurrencyButton.action = #selector(changeConcurrency)
        concurrencyButton.toolTip = L10n.text("sftp_browser_window_controller.maximum_simultaneous_file_transfers_files_inside_folders_share_this")
        concurrencyButton.setAccessibilityLabel(L10n.text("sftp_browser_window_controller.maximum_simultaneous_file_transfers"))
        let queueTitle = label(L10n.text("sftp.browser.transfers")); queueTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        queueSummary.font = .systemFont(ofSize: 11); queueSummary.textColor = .secondaryLabelColor
        queueSummary.lineBreakMode = .byTruncatingTail
        queueSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [queueTitle, queueSummary, NSView(), concurrencyButton, cancel, retry, clear]); actions.spacing = 8
        let queueScroll = NSScrollView(); queueScroll.documentView = queue
        queueScroll.hasVerticalScroller = true; queueScroll.hasHorizontalScroller = true
        queueScroll.borderType = .lineBorder; queueScroll.autohidesScrollers = true
        queue.target = self; queue.doubleAction = #selector(showNameConversions)
        queue.identifier = .init("Docklark.SFTP.TransferQueue")
        queue.contextMenu = { [weak self] row in self?.makeTransferMenu(row: row) ?? NSMenu() }
        queue.delegate = self; queue.dataSource = self; queue.allowsMultipleSelection = true; queue.rowHeight = 36
        queue.style = .fullWidth
        queue.usesAlternatingRowBackgroundColors = true; queue.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (id, title, width) in [("name", L10n.text("sftp_browser_window_controller.task"), 215.0), ("state", L10n.text("sftp_browser_window_controller.status"), 100.0), ("progress", L10n.text("sftp_browser_window_controller.progress_size"), 190.0), ("speed", L10n.text("sftp_browser_window_controller.average_speed"), 100.0), ("detail", L10n.text("sftp_browser_window_controller.path_result"), 330.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width
            column.minWidth = id == "detail" ? 180 : width
            column.resizingMask = id == "detail" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            queue.addTableColumn(column)
        }
        queue.setAccessibilityLabel(L10n.text("sftp_browser_window_controller.file_transfer_queue"))
        let queueArea = NSView(); pin(queueScroll, to: queueArea)
        let emptyTitle = label(L10n.text("sftp.browser.empty")); emptyTitle.font = .systemFont(ofSize: 13, weight: .medium)
        let emptyHint = label(L10n.text("sftp.browser.empty_hint")); emptyHint.textColor = .secondaryLabelColor
        queueEmpty.orientation = .vertical; queueEmpty.alignment = .centerX; queueEmpty.spacing = 6
        queueEmpty.addArrangedSubview(emptyTitle); queueEmpty.addArrangedSubview(emptyHint)
        queueEmpty.translatesAutoresizingMaskIntoConstraints = false; queueArea.addSubview(queueEmpty)
        NSLayoutConstraint.activate([
            queueEmpty.centerXAnchor.constraint(equalTo: queueArea.centerXAnchor),
            queueEmpty.centerYAnchor.constraint(equalTo: queueArea.centerYAnchor, constant: 10),
            queueEmpty.widthAnchor.constraint(lessThanOrEqualTo: queueArea.widthAnchor, constant: -24)
        ])
        progressBar.isIndeterminate = false; progressBar.minValue = 0; progressBar.maxValue = 1; progressBar.style = .bar
        detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor; detail.maximumNumberOfLines = 2
        let separator = NSBox(); separator.boxType = .separator
        let root = NSStackView(views: [header, compact, split, separator, actions, queueArea, progressBar, detail, footer])
        browserRoot = root; compactRows = [separator, actions, queueArea, progressBar, detail]
        root.detachesHiddenViews = true
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        root.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(root)
        rootPadding = [root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12), content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: 12), root.topAnchor.constraint(equalTo: content.topAnchor, constant: 12), content.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: 12)]
        NSLayoutConstraint.activate(rootPadding)
        for child in [header, compact, split, separator, actions, queueArea, progressBar, detail, footer] {
            let width = child.widthAnchor.constraint(equalTo: root.widthAnchor); width.isActive = true
            rowWidths.append((child, width))
        }
        queueArea.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        queueArea.heightAnchor.constraint(lessThanOrEqualToConstant: 170).isActive = true
        let queueHeight = queueArea.heightAnchor.constraint(equalTo: root.heightAnchor, multiplier: 0.23)
        queueHeightConstraint = queueHeight
        queueHeight.priority = .defaultHigh; queueHeight.isActive = true
        splitMinimumHeight = split.heightAnchor.constraint(greaterThanOrEqualToConstant: 310); splitMinimumHeight?.isActive = true
        updateQueue()
        applyPresentation()
    }
    private func bind(_ pane: SFTPFilePane) {
        let remote = pane.remote
        pane.isSessionCurrent = { [weak self] in self?.isAvailable == true }
        if remote {
            pane.onEditFile = { [weak self] entry in self?.editRemoteFile(entry) }
            pane.onPreviewFile = { [weak self] entry in self?.previewRemoteFile(entry) }
            pane.onComposeFile = { [weak self] entry in
                guard let self, let session = session as? SSHSession, let path = try? remotePane.location.appending(entry.rawName) else { return }
                DockerComposeCoordinator.shared.open(session, file: path)
            }
            pane.onCrossTransfer = { [weak self] entries in
                guard let self, isAvailable, let session, let parent = remotePane.window else { return }
                let paths = entries.compactMap { try? remotePane.location.appending($0.rawName) }
                SFTPCrossHostController.shared.choose(source: session, paths: paths, parent: parent)
            }
            pane.onBrowseTree = { [weak self] in self?.browseRemoteTree() }
        }
        pane.onChooseUpload = { [weak self] in self?.chooseUpload() }
        pane.onNavigatePath = { [weak self] path in self?.navigate(remote: remote, path: path, userInitiated: true) }
        pane.onNavigate = { [weak self] path in self?.navigate(remote: remote, path: path, userInitiated: true) }
        pane.onTransfer = { [weak self] entries in
            guard let self else { return }
            if remote {
                self.enqueueDownloads(entries.compactMap { try? self.remotePane.location.appending($0.rawName) })
            } else {
                self.enqueueUploads(entries.map { URL(fileURLWithPath: self.localPane.directory).appendingPathComponent($0.name) })
            }
        }
        pane.onUpload = { [weak self] in self?.enqueueUploads($0) }
        pane.onDownload = { [weak self] in self?.enqueueDownloads($0) }
        pane.onCreateFile = { [weak self] in self?.createRemoteTextFile() }
        pane.onCreateDirectory = { [weak self] in self?.createDirectory(remote: remote) }
        pane.onRename = { [weak self] in self?.rename($0, remote: remote) }
        pane.onDelete = { [weak self] in self?.delete($0, remote: remote) }
    }
    private func checkSession() {
        guard !closed else { return }
        if valid, !isAvailable {
            RuntimeLog.shared.debug("sftp_ui", "session_invalidated", fields: ["generation": generation.uuidString])
            valid = false; cancelAll()
            banner.stringValue = L10n.text("sftp_browser_window_controller.the_original_ssh_connection_ended_or_reconnected_this_window")
            localPane.available = false; remotePane.available = false
            updateBrowserControls()
            updateQueueActions()
        }
        updateFollowPresentation()
        if !valid, !isEmbedded, window?.isVisible != true, textEditors.allObjects.allSatisfy({ $0.window?.isVisible != true }), directoryTree?.window?.isVisible != true {
            window?.close()
        }
    }
    private func connectRemote(path: SFTPRemotePath) {
        RuntimeLog.shared.debug("sftp_ui", "resolve_endpoint", fields: ["generation": generation.uuidString,
            "available": String(isAvailable), "has_endpoint": String(endpoint != nil)])
        guard isAvailable else { checkSession(); return }
        connectionError = nil
        guard let endpoint = session?.sftpEndpoint, endpoint.generation == generation else {
            let reason = session?.auxiliaryUnavailableReason ?? L10n.text("sftp_browser_window_controller.ssh_endpoint_information_is_temporarily_unavailable")
            connectionError = reason
            RuntimeLog.shared.record(.error, "sftp_ui", "endpoint_unavailable", fields: ["generation": generation.uuidString,
                "session_present": String(session != nil), "can_open": String(session?.canOpenSFTP == true)])
            remotePane.showError(reason + L10n.text("sftp_browser_window_controller.click_refresh_to_try_again_the_terminal_connection_is"))
            if let pendingFollowPath { followFailure = (pendingFollowPath, reason); self.pendingFollowPath = nil; updateFollowPresentation() }
            return
        }
        self.endpoint = endpoint
        remotePane.directoryScope = SFTPDirectoryScope(endpoint: endpoint)
        navigate(remote: true, path: path)
    }
    private func navigate(remote: Bool, path: String, userInitiated: Bool = false) { navigate(remote: remote, path: SFTPRemotePath(path), userInitiated: userInitiated) }
    private func navigate(remote: Bool, path: SFTPRemotePath, userInitiated: Bool = false) {
        if remote, userInitiated, followPath.state == .on {
            followedPath = terminalDirectoryProvider?()?.path; pendingFollowPath = nil; followFailure = nil; manuallyBrowsed = true
        }
        RuntimeLog.shared.debug("sftp_ui", "navigation_requested", fields: ["generation": generation.uuidString,
            "side": remote ? "remote" : "local", "available": String(isAvailable), "has_endpoint": String(endpoint != nil)])
        guard isAvailable else { checkSession(); return }
        if remote, endpoint == nil { connectRemote(path: path); return }
        let pane = remote ? remotePane : localPane
        let requested = path.isEmpty ? SFTPRemotePath(remote ? "." : NSHomeDirectory()) : path
        let path: SFTPRemotePath
        if remote { path = requested }
        else {
            guard let text = requested.utf8 else { pane.showError(SFTPError.invalidPath.localizedDescription); return }
            path = SFTPRemotePath((text as NSString).expandingTildeInPath)
        }
        let token = SFTPCancellation(), id = UUID(), endpoint = self.endpoint
        let trace = RuntimeTrace("sftp_ui", "list_directory", fields: ["generation": generation.uuidString,
            "listing_id": id.uuidString, "side": remote ? "remote" : "local",
            "replaces_pending": String(listingTokens[remote] != nil)])
        listingTokens[remote]?.1.cancel(); listingTokens[remote] = (id, token)
        pane.busy = true
        if remote { remoteReady = false; connectionError = nil } else { localReady = false }
        updateBrowserControls()
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<(SFTPRemotePath, [SFTPEntry]), Error>
            do {
                try token.check()
                if remote {
                    guard let endpoint else { throw SFTPError.invalidTarget }
                    let client = try SFTPClient(endpoint: endpoint, cancellation: token); defer { client.close() }
                    let listing = try client.listDirectory(path); result = .success((listing.path, listing.entries))
                } else {
                    let url = URL(fileURLWithPath: try path.localString(), isDirectory: true).standardizedFileURL
                    result = .success((SFTPRemotePath(url.path), try SFTPLocalBrowser.list(url)))
                }
            } catch { trace.fail(error); result = .failure(error) }
            await MainActor.run {
                guard let self, self.isAvailable, self.listingTokens[remote]?.0 == id else {
                    trace.finish("stale_reply_ignored"); return
                }
                self.listingTokens.removeValue(forKey: remote)
                let pane = remote ? self.remotePane : self.localPane
                switch result {
                case .success(let listing):
                    trace.finish("displayed", fields: ["entries": String(listing.1.count)])
                    pane.show(path: listing.0, entries: listing.1, isHome: remote && requested == ".")
                    if remote {
                        self.remoteReady = true; self.connectionError = nil
                    } else { self.localReady = true }
                case .failure(let error):
                    let reason = SFTPPath.display(error.localizedDescription)
                    if remote { self.connectionError = reason }
                    pane.showError(reason + (remote ? L10n.text("sftp_browser_window_controller.click_refresh_to_try_again_the_terminal_connection_is") : ""))
                }
                if remote, self.pendingFollowPath == requested.utf8 {
                    self.pendingFollowPath = nil
                    switch result {
                    case .success: self.followedPath = requested.utf8; self.followFailure = nil; self.manuallyBrowsed = false
                    case .failure(let error): self.followFailure = (requested.display, error.localizedDescription)
                    }
                }
                self.updateBrowserControls()
                self.updateCompactSummary()
                self.updateFollowPresentation()
            }
        }
    }
    private func refreshBoth() {
        navigate(remote: false, path: localPane.directory); navigate(remote: true, path: remotePane.location)
    }
    @objc private func toggleHidden(_ button: NSButton) {
        compactHiddenItem?.state = button.state
        RuntimeLog.shared.debug("sftp_ui", "hidden_files_changed", fields: ["visible": String(button.state == .on), "generation": generation.uuidString])
        localPane.showsHidden = button.state == .on; remotePane.showsHidden = button.state == .on
    }
    private func chooseUpload() {
        guard isAvailable, remoteReady else { message(L10n.text("sftp_browser_window_controller.load_the_remote_folder_first"), L10n.text("sftp_browser_window_controller.the_remote_sftp_folder_is_not_ready_click_refresh")); return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = true
        panel.prompt = L10n.text("sftp_browser_window_controller.add_to_upload_queue")
        let accepted = panel.runModal() == .OK
        RuntimeLog.shared.debug("sftp_ui", "upload_chooser_returned", fields: ["accepted": String(accepted),
            "selected_count": String(accepted ? panel.urls.count : 0), "generation": generation.uuidString])
        if accepted { enqueueUploads(panel.urls) }
    }
    private func enqueueUploads(_ urls: [URL]) {
        RuntimeLog.shared.debug("sftp_ui", "upload_requested", fields: ["items": String(urls.count), "generation": generation.uuidString,
            "available": String(isAvailable), "remote_ready": String(remoteReady), "remote_busy": String(remotePane.busy)])
        guard isAvailable, remoteReady, !remotePane.busy else { return }
        enqueue(urls.map { .upload($0, remotePane.location) })
    }
    private func enqueueDownloads(_ paths: [SFTPRemotePath]) {
        RuntimeLog.shared.debug("sftp_ui", "download_requested", fields: ["items": String(paths.count), "generation": generation.uuidString,
            "available": String(isAvailable), "remote_ready": String(remoteReady), "local_ready": String(localReady)])
        guard isAvailable, remoteReady, localReady, !localPane.busy else { return }
        enqueue(paths.map { .download($0, URL(fileURLWithPath: localPane.directory, isDirectory: true)) })
    }
    private func enqueue(_ requests: [SFTPBrowserRequest]) {
        RuntimeLog.shared.debug("sftp_ui", "queue_append", fields: ["generation": generation.uuidString,
            "requested": String(requests.count), "existing": String(jobs.count)])
        guard jobs.count + requests.count <= 200 else { message(L10n.text("sftp_browser_window_controller.transfer_queue_full"), L10n.text("sftp_browser_window_controller.the_queue_can_hold_up_to_200_tasks_clear")); return }
        jobs.append(contentsOf: requests.map { SFTPBrowserJob(request: $0) }); updateQueue(); runNext()
    }
    @objc private func changeConcurrency() {
        maxConcurrentFiles = concurrencyButton.indexOfSelectedItem + 1
        defaults.set(maxConcurrentFiles, forKey: "Docklark.SFTP.MaxConcurrentFiles")
        scheduler?.setConcurrency(maxConcurrentFiles)
        activity = .init(activeFiles: activity.activeFiles, preparing: activity.preparing,
                         limit: maxConcurrentFiles, requestedLimit: maxConcurrentFiles)
        updateQueue()
    }
    private func runNext() {
        guard isAvailable, let endpoint, mutationToken == nil else { return }
        if scheduler == nil {
            scheduler = SFTPTransferScheduler(endpoint: endpoint, maxConcurrentFiles: maxConcurrentFiles) { [weak self] event in
                // Preserve the scheduler's event order, including final progress
                // before completion, when crossing to AppKit's main thread.
                DispatchQueue.main.async { [weak self] in self?.handleTransferEvent(event) }
            }
        }
        for job in jobs where job.state == .waiting && !submittedJobs.contains(job.id) {
            submittedJobs.insert(job.id)
            scheduler?.enqueue(id: job.id, request: job.request, cancellation: job.cancellation)
        }
        updateMutationAvailability()
    }
    private func handleTransferEvent(_ event: SFTPTransferEvent) {
        guard !closed else { return }
        switch event {
        case .started(let id):
            guard let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].state == .waiting else { return }
            jobs[index].state = .running
            jobs[index].timing.start(at: ProcessInfo.processInfo.systemUptime)
            scheduleQueueRefresh()
        case .progress(let id, let progress): receive(progress, for: id)
        case .finished(let id, let result):
            finished(id, result: result.mapError { $0 as any Error })
        case .activity(let value): activity = value; scheduleQueueRefresh()
        case .nameConverted(let id, let value):
            guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
            jobs[index].nameConversions.append(value)
            scheduleQueueRefresh()
        case .cleanupWarning(let id, let issue):
            guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
            jobs[index].cleanupWarnings.append(issue.description)
        }
    }
    private func scheduleQueueRefresh() {
        guard !queueRefreshScheduled else { return }; queueRefreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }; self.queueRefreshScheduled = false
            if !self.closed { self.updateQueue() }
        }
    }
    private func updateMutationAvailability() {
        let allowed = isAvailable && !hasActiveJobs && mutationToken == nil
        localPane.mayMutate = allowed && localReady; remotePane.mayMutate = allowed && remoteReady
    }
    private func updateBrowserControls() {
        let ready = isAvailable && remoteReady && localReady && !localPane.busy && !remotePane.busy
        localPane.transferAvailable = ready; remotePane.transferAvailable = ready
        localPane.chooseUploadAvailable = isAvailable && remoteReady && !remotePane.busy
        compactUpload?.isEnabled = localPane.chooseUploadAvailable
        destinationButton?.isEnabled = isAvailable && !localPane.busy
        updateMutationAvailability()
    }
    private func updateQueueActions() {
        let selected = queue.selectedRowIndexes.compactMap { jobs.indices.contains($0) ? jobs[$0] : nil }
        cancelButton?.isEnabled = isAvailable && selected.contains { ($0.state == .waiting || $0.state == .running) && !$0.cancellation.isCancelled }
        retryButton?.isEnabled = isAvailable && selected.contains { $0.state == .failed || $0.state == .cancelled }
        clearButton?.isEnabled = jobs.contains { $0.state != .running && $0.state != .waiting }
        concurrencyButton.isEnabled = isAvailable
    }
    private func receive(_ progress: SFTPProgress, for id: UUID) {
        guard !closed, let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].state == .running else { return }
        RuntimeLog.shared.debug("sftp_ui", "transfer_progress", fields: ["job": id.uuidString,
            "bytes": String(progress.completedBytes), "total_bytes": String(progress.totalBytes),
            "files": String(progress.completedFiles), "total_files": String(progress.totalFiles)])
        jobs[index].progress = progress; scheduleQueueRefresh()
    }
    private func finished(_ id: UUID, result: Result<Void, Error>) {
        guard !closed, let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        submittedJobs.remove(id)
        jobs[index].timing.finish(at: ProcessInfo.processInfo.systemUptime)
        switch result {
        case .success:
            jobs[index].state = .completed
            if let destination = jobs[index].progress?.destinationPath {
                jobs[index].detail = L10n.text("sftp_browser_window_controller.completed_saved_at", SFTPPath.display(destination))
            } else { jobs[index].detail = L10n.text("sftp_browser_window_controller.completed_existing_files_preserved") }
        case .failure(let error):
            jobs[index].state = jobs[index].cancellation.isCancelled ? .cancelled : .failed
            jobs[index].detail = SFTPPath.display(error.localizedDescription)
        }
        if !jobs[index].nameConversions.isEmpty {
            jobs[index].detail += "\n" + L10n.text("sftp.names.converted_count", String(jobs[index].nameConversions.count))
        }
        if !jobs[index].cleanupWarnings.isEmpty {
            jobs[index].detail += "\n" + jobs[index].cleanupWarnings.joined(separator: "\n")
        }
        updateMutationAvailability(); updateQueue()
        if !hasActiveJobs && isAvailable { refreshBoth() }
        runNext()
    }
    private func cancelSelected() {
        RuntimeLog.shared.debug("sftp_ui", "cancel_selected", fields: ["generation": generation.uuidString, "items": String(queue.selectedRowIndexes.count)])
        cancelJobs(selectedJobIDs)
    }
    private func cancelJobs(_ ids: Set<UUID>) {
        guard isAvailable else { return }
        for index in jobs.indices where ids.contains(jobs[index].id) && (jobs[index].state == .waiting || jobs[index].state == .running) {
            jobs[index].cancellation.cancel(); scheduler?.cancel(jobs[index].id)
            if jobs[index].state == .waiting && !submittedJobs.contains(jobs[index].id) { jobs[index].state = .cancelled }
        }
        updateQueue()
    }
    private func retrySelected() {
        RuntimeLog.shared.debug("sftp_ui", "retry_selected", fields: ["generation": generation.uuidString, "items": String(queue.selectedRowIndexes.count)])
        retryJobs(selectedJobIDs)
    }
    private func retryJobs(_ ids: Set<UUID>) {
        guard isAvailable else { return }
        let requests = jobs.compactMap { job -> SFTPBrowserRequest? in
            guard ids.contains(job.id), job.state == .failed || job.state == .cancelled else { return nil }
            return job.request
        }
        enqueue(requests)
    }
    private func cancelAll() {
        RuntimeLog.shared.debug("sftp_ui", "cancel_all", fields: ["generation": generation.uuidString,
            "jobs": String(jobs.count), "listings": String(listingTokens.count), "mutation": String(mutationToken != nil)])
        listingTokens.values.forEach { $0.1.cancel() }; listingTokens.removeAll()
        mutationToken?.cancel(); scheduler?.shutdown()
        for index in jobs.indices {
            jobs[index].cancellation.cancel(); scheduler?.cancel(jobs[index].id)
            if jobs[index].state == .waiting && !submittedJobs.contains(jobs[index].id) { jobs[index].state = .cancelled }
        }
        updateQueue()
    }
    private func updateQueue() {
        updatingQueue = true
        let selection = IndexSet(jobs.indices.filter { selectedJobIDs.contains(jobs[$0].id) })
        queue.reloadData(); queue.selectRowIndexes(selection, byExtendingSelection: false)
        selectedJobIDs = Set(selection.map { jobs[$0].id }); updatingQueue = false
        queueEmpty.isHidden = !jobs.isEmpty
        queue.usesAlternatingRowBackgroundColors = !jobs.isEmpty
        progressBar.isHidden = jobs.isEmpty
        queueSummary.stringValue = L10n.text("sftp.browser.summary", String(jobs.count),
            String(jobs.filter { $0.state == .running }.count), String(jobs.filter { $0.state == .waiting }.count),
            String(jobs.filter { $0.state == .completed }.count), String(jobs.filter { $0.state == .failed }.count))
        queueSummary.toolTip = queueSummary.stringValue
        updateQueueActions()
        let progressing = jobs.compactMap(\.progress)
        let bytes = progressing.reduce(0.0) { $0 + Double($1.completedBytes) }
        let total = progressing.reduce(0.0) { $0 + Double($1.totalBytes) }
        let files = progressing.reduce(0) { $0 + $1.completedFiles }
        let totalFiles = progressing.reduce(0) { $0 + $1.totalFiles }
        progressBar.doubleValue = total > 0 ? min(1, bytes / total) : (hasActiveJobs ? 0 : (jobs.last?.state == .completed ? 1 : 0))
        if hasActiveJobs {
            let now = ProcessInfo.processInfo.systemUptime
            let speed = jobs.filter { $0.state == .running }.reduce(0.0) {
                $0 + Double($1.averageSpeed(at: now) ?? 0)
            }
            let speedBytes = UInt64(min(speed, Double(Int64.max)))
            let waiting = jobs.filter { $0.state == .waiting }.count
            let limited = activity.limit < activity.requestedLimit ? L10n.text("sftp_browser_window_controller.configured_channel_limit", "\(activity.requestedLimit)") : ""
            detail.stringValue = L10n.text("sftp_browser_window_controller.transferring_preparing_waiting_total_s_files", "\(activity.activeFiles)", "\(activity.limit)", "\(limited)", "\(activity.preparing)", "\(waiting)", "\(SFTPFilePane.bytes(speedBytes))", "\(files)", "\(totalFiles)")
            if let index = queue.selectedRowIndexes.first, jobs.indices.contains(index), let progress = jobs[index].progress {
                detail.stringValue += "\n" + SFTPPath.display(progress.currentPath)
            }
        } else {
            detail.stringValue = jobs.last?.detail ?? L10n.text("sftp_browser_window_controller.ready_existing_files_and_folders_are_never_overwritten_or")
        }
        detail.toolTip = detail.stringValue
        updateCompactSummary()
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updatingQueue else { return }
        selectedJobIDs = Set(queue.selectedRowIndexes.compactMap { jobs.indices.contains($0) ? jobs[$0].id : nil })
        updateQueueActions()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { jobs.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard jobs.indices.contains(row) else { return nil }
        let job = jobs[row]
        var text = ""
        switch tableColumn?.identifier.rawValue {
        case "name": text = SFTPPath.display(job.request.name)
        case "state":
            let cell = (tableView.makeView(withIdentifier: SFTPStatusCell.reuseIdentifier, owner: nil) as? SFTPStatusCell) ?? SFTPStatusCell(frame: .zero)
            let style: (String, NSColor)
            switch job.state {
            case .waiting: style = ("clock", .secondaryLabelColor)
            case .running: style = ("arrow.up.arrow.down", .controlAccentColor)
            case .completed: style = ("checkmark.circle.fill", .systemGreen)
            case .failed: style = ("exclamationmark.triangle.fill", .systemRed)
            case .cancelled: style = ("xmark.circle", .secondaryLabelColor)
            }
            cell.configure(title: job.state.title, symbol: style.0, color: style.1); return cell
        case "progress":
            if let progress = job.progress {
                let percent = job.state == .completed ? 100 : Int(progress.fraction * 100)
                text = "\(percent)% · \(SFTPFilePane.bytes(progress.completedBytes))/\(SFTPFilePane.bytes(progress.totalBytes))"
            } else { text = job.state == .running ? L10n.text("sftp_browser_window_controller.preparing") : (job.state == .completed ? "100%" : "—") }
        case "speed":
            if let speed = job.averageSpeed(at: ProcessInfo.processInfo.systemUptime) {
                text = speed == 0 ? "0 B/s" : SFTPFilePane.bytes(speed) + "/s"
            } else { text = "—" }
        case "detail": text = job.detail.isEmpty ? SFTPPath.display(job.request.description) : job.detail
        default: break
        }
        if tableColumn?.identifier.rawValue == "progress" {
            let cell = (tableView.makeView(withIdentifier: SFTPProgressCell.reuseIdentifier, owner: nil) as? SFTPProgressCell) ?? SFTPProgressCell(frame: .zero)
            cell.configure(title: text, fraction: job.state == .completed ? 1 : job.progress?.fraction)
            return cell
        }
        let identifier = NSUserInterfaceItemIdentifier("SFTP.Queue." + (tableColumn?.identifier.rawValue ?? "text"))
        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? SFTPQueueTextCell) ?? SFTPQueueTextCell(frame: .zero)
        cell.identifier = identifier
        cell.configure(text: text, tooltip: SFTPPath.display(job.request.description) + (job.detail.isEmpty ? "" : "\n" + job.detail)
            + (job.nameConversions.isEmpty ? "" : "\n" + job.nameConversions.prefix(12).map(\.description).joined(separator: "\n")))
        return cell
    }
    func makeTransferMenu(row: Int) -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        guard jobs.indices.contains(row) else { queue.deselectAll(nil); return menu }
        if !queue.selectedRowIndexes.contains(row) { queue.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        let ids = Set(queue.selectedRowIndexes.compactMap { jobs.indices.contains($0) ? jobs[$0].id : nil })
        let selected = jobs.filter { ids.contains($0.id) }
        func add(_ title: String, enabled: Bool = true, action: @escaping (SFTPBrowserWindowController) -> Void) {
            let item = ActionMenuItem(title) { [weak self] in
                guard let self, !self.closed, self.jobs.contains(where: { ids.contains($0.id) }) else { return }
                action(self)
            }
            item.isEnabled = enabled; menu.addItem(item)
        }
        func exists(_ url: URL, directory: Bool = false) -> Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && (!directory || isDirectory.boolValue)
        }
        if selected.count == 1, let job = selected.first {
            let id = job.id
            let paths = SFTPTransferMenuPaths(request: job.request, completed: job.state == .completed, destinationPath: job.progress?.destinationPath)
            add(paths.upload ? toolText("在 Finder 中显示源文件", "Reveal source in Finder") : toolText("在 Finder 中显示下载文件", "Reveal download in Finder"),
                enabled: paths.localFile.map { exists($0) } ?? false) { browser in
                guard let current = browser.jobs.first(where: { $0.id == id }),
                      let file = SFTPTransferMenuPaths(request: current.request, completed: current.state == .completed,
                          destinationPath: current.progress?.destinationPath).localFile, exists(file) else { return }
                browser.revealTransferFile(file)
            }
            add(paths.upload ? toolText("打开本地所在目录", "Open local containing folder") : toolText("打开下载目标目录", "Open download folder"),
                enabled: exists(paths.localDirectory, directory: true)) { browser in
                guard exists(paths.localDirectory, directory: true) else { return }; browser.openTransferDirectory(paths.localDirectory)
            }
            add(paths.upload ? toolText("复制本地源路径", "Copy local source path") : toolText("复制本地路径", "Copy local path")) { browser in
                browser.transferPasteboard.clearContents(); browser.transferPasteboard.setString(paths.localCopy.path, forType: .string)
            }
            menu.addItem(.separator())
            add(paths.upload ? toolText("打开远端目标目录", "Open remote destination folder") : toolText("打开远端源目录", "Open remote source folder"),
                enabled: isAvailable) { browser in
                guard browser.isAvailable else { return }
                browser.setCompactQueueExpanded(false)
                if !browser.isEmbedded { browser.present() }
                browser.navigate(remote: true, path: paths.remoteDirectory, userInitiated: true)
            }
            add(paths.upload ? toolText("复制远端目标目录", "Copy remote destination folder") : toolText("复制远端源路径", "Copy remote source path")) { browser in
                SFTPPathPasteboard.write([paths.remoteCopy], to: browser.transferPasteboard, remote: true)
            }
            if !job.nameConversions.isEmpty {
                add(L10n.text("sftp.names.conversion_details")) { $0.presentNameConversions(for: id) }
            }
            menu.addItem(.separator())
        }
        add(L10n.text("sftp_browser_window_controller.cancel_selected"),
            enabled: isAvailable && selected.contains { ($0.state == .waiting || $0.state == .running) && !$0.cancellation.isCancelled }) { $0.cancelJobs(ids) }
        add(L10n.text("sftp_browser_window_controller.retry_selected"),
            enabled: isAvailable && selected.contains { $0.state == .failed || $0.state == .cancelled }) { $0.retryJobs(ids) }
        add(toolText("复制结果／错误信息", "Copy result / error details")) { browser in
            let text = browser.jobs.filter { ids.contains($0.id) }.map { $0.request.name + " · " + $0.state.title + "\n" + $0.detail }.joined(separator: "\n\n")
            browser.transferPasteboard.clearContents(); browser.transferPasteboard.setString(text, forType: .string)
        }
        add(toolText("移除已结束记录", "Remove finished records"), enabled: selected.contains { $0.state != .running && $0.state != .waiting }) { browser in
            browser.jobs.removeAll { ids.contains($0.id) && $0.state != .running && $0.state != .waiting }
            browser.updateQueue()
        }
        return menu
    }

    @objc private func showNameConversions() {
        guard jobs.indices.contains(queue.clickedRow) else { return }
        presentNameConversions(for: jobs[queue.clickedRow].id)
    }
    private func presentNameConversions(for id: UUID) {
        let values = jobs.first(where: { $0.id == id })?.nameConversions ?? []
        guard !values.isEmpty else { return }
        let alert = NSAlert(); alert.messageText = L10n.text("sftp.names.conversion_details")
        alert.informativeText = L10n.text("sftp.names.converted_count", String(values.count))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 680, height: 300))
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false; text.isSelectable = true; text.isVerticallyResizable = true
        text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
        text.string = values.map(\.description).joined(separator: "\n")
        scroll.documentView = text; scroll.hasVerticalScroller = true
        alert.accessoryView = scroll; alert.addButton(withTitle: L10n.text("common.ok")); alert.runModal()
    }
    private func askName(_ title: String, initial: String = "", original: String? = nil) -> String? {
        let input = NSTextField(string: initial); input.frame.size = NSSize(width: 360, height: 26)
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = L10n.text("sftp_browser_window_controller.enter_one_name_without_existing_destinations_will_not_be")
        if let original { alert.informativeText += "\n" + L10n.text("sftp.names.original", original) }
        alert.accessoryView = input; alert.addButton(withTitle: L10n.text("common.ok")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        do { try SFTPPath.validateName(input.stringValue); return input.stringValue }
        catch { message(L10n.text("sftp_browser_window_controller.invalid_name"), error.localizedDescription); return nil }
    }
    private func createDirectory(remote: Bool) {
        guard let name = askName(L10n.text("sftp_browser_window_controller.new_folder", "\(remote ? L10n.text("sftp_browser_window_controller.remote") : L10n.text("sftp_browser_window_controller.local"))")) else { return }
        mutate(.create(name), remote: remote)
    }
    private func rename(_ entry: SFTPEntry, remote: Bool) {
        guard let name = askName(L10n.text("sftp_browser_window_controller.rename_item", "\(remote ? L10n.text("sftp_browser_window_controller.remote") : L10n.text("sftp_browser_window_controller.local"))"), initial: (try? SFTPLocalName.suggested(entry.rawName, directory: entry.attributes.kind == .directory)) ?? entry.name, original: entry.rawName.needsConversion ? entry.rawName.display : nil), Data(name.utf8) != entry.rawName.rawBytes else { return }
        mutate(.rename(entry.rawName, name), remote: remote)
    }
    private func delete(_ entries: [SFTPEntry], remote: Bool) {
        guard !entries.isEmpty else { return }
        let pane = remote ? remotePane : localPane
        let target = (remote ? entryLabel + "：" : L10n.text("sftp_browser_window_controller.local_2")) + pane.directory
        let names = entries.prefix(12).map { SFTPPath.display($0.name) }.joined(separator: "\n")
        guard confirm(L10n.plural("sftp_browser_window_controller.permanently_delete_items", count: entries.count), L10n.text("sftp_browser_window_controller.n_nitems_will_not_be_moved_to_trash_non", "\(target)", "\(names)"), accept: L10n.text("common.delete")) else { return }
        mutate(.remove(entries), remote: remote)
    }
    private func mutate(_ operation: SFTPBrowserMutation, remote: Bool, completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        let trace = RuntimeTrace("sftp_ui", "file_mutation", fields: ["generation": generation.uuidString,
            "side": remote ? "remote" : "local", "operation": operation.diagnosticKind,
            "available": String(isAvailable), "jobs_active": String(hasActiveJobs)])
        guard isAvailable, !hasActiveJobs, mutationToken == nil else {
            trace.finish("blocked"); message(L10n.text("sftp_browser_window_controller.file_changes_unavailable"), L10n.text("sftp_browser_window_controller.wait_for_the_current_transfer_or_file_operation_to")); return
        }
        let pane = remote ? remotePane : localPane
        guard !pane.busy, remote ? remoteReady : localReady else { trace.finish("pane_not_ready"); return }
        let directory = pane.location, endpoint = self.endpoint, token = SFTPCancellation()
        mutationToken = token; localPane.mayMutate = false; remotePane.mayMutate = false
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<Void, Error>
            do {
                try token.check()
                let client: SFTPClient?
                if remote {
                    guard let endpoint else { throw SFTPError.invalidTarget }
                    client = try SFTPClient(endpoint: endpoint, cancellation: token)
                } else { client = nil }
                defer { client?.close() }
                try operation.run(remote: remote, directory: directory, client: client, cancellation: token); result = .success(())
            } catch { trace.fail(error); result = .failure(error) }
            await MainActor.run {
                guard let self, !self.closed, self.mutationToken === token else { trace.finish("stale_reply_ignored"); return }
                if case .success = result { trace.finish() }
                self.mutationToken = nil; self.localPane.mayMutate = true; self.remotePane.mayMutate = true
                if case .failure(let error) = result, self.isAvailable { message(L10n.text("sftp_browser_window_controller.file_operation_incomplete"), error.localizedDescription) }
                self.refreshBoth(); self.runNext()
                if case .success = result { completion?(self.isAvailable) } else { completion?(false) }
            }
        }
    }
    private func makeFollowButton() -> NSButton {
        let button = WorkspaceHoverButton(title: "", target: self, action: #selector(showFollowMenu(_:)))
        button.bezelStyle = .rounded; button.controlSize = .small; button.font = .systemFont(ofSize: 11)
        button.cell?.lineBreakMode = .byTruncatingTail
        button.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 132 : 118).isActive = true
        button.identifier = .init("Docklark.Files.DirectoryFollow")
        followButtons.append(button); return button
    }
    @objc private func showFollowMenu(_ sender: NSButton) {
        updateFollowPresentation()
        let menu = NSMenu(); menu.autoenablesItems = false
        let summary = NSMenuItem(title: followStatus.title, action: nil, keyEquivalent: ""); summary.isEnabled = false; menu.addItem(summary)
        let toggle = ActionMenuItem(followPath.state == .on ? toolText("停止跟随", "Stop following") : toolText("开启跟随…", "Enable following…")) { [weak self] in
            guard let self else { return }; self.setDirectoryFollowEnabled(self.followPath.state != .on)
        }
        toggle.isEnabled = isAvailable; menu.addItem(toggle)
        let retry = ActionMenuItem(toolText("立即同步／重试", "Sync now / retry")) { [weak self] in self?.retryDirectoryFollow() }
        retry.isEnabled = isAvailable && followPath.state == .on; menu.addItem(retry)
        let integration = ActionMenuItem(toolText("启用 Shell 集成…", "Enable shell integration…")) { [weak self] in
            guard let self, let session = self.session as? SSHSession, self.isAvailable else { return }
            session.chooseShellIntegration()
        }
        integration.isEnabled = (session as? SSHSession)?.canSendCommands == true; menu.addItem(integration)
        menu.addItem(ActionMenuItem(toolText("状态与使用说明", "Status and instructions")) { [weak self] in
            guard let self else { return }; message(self.followStatus.title, self.followDetail)
        })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }
    func setDirectoryFollowEnabled(_ enabled: Bool) {
        followPath.state = enabled ? .on : .off; toggleFollow()
    }
    @objc private func toggleFollow() {
        defer { updateFollowPresentation() }
        followHostChanged = false; followFailure = nil; manuallyBrowsed = false
        guard followPath.state == .on else {
            cancelPendingFollow(); confirmedOSCHost = nil; return
        }
        // Confirmation runs a nested event loop. Do not let the refresh timer follow
        // an endpoint before its OSC host has been confirmed.
        followPath.state = .off; cancelPendingFollow(); confirmedOSCHost = nil
        guard isAvailable, let url = terminalDirectoryProvider?(), let hostname = url.host, !hostname.isEmpty else {
            if isAvailable {
                message(toolText("尚未收到终端目录", "Terminal directory unavailable"),
                        toolText("请先回到 SSH 入口主机的 Bash 或 Zsh 提示符，再从目录跟随菜单启用 Shell 集成；收到目录后重新开启跟随。集成仅作用于当前会话。", "Return to the SSH entry host's Bash or Zsh prompt and enable shell integration from the follow menu. Enable following again once a directory arrives. Integration is session-only."))
            }
            return
        }
        let accepted = approveDirectoryFollow?(entryLabel, url) ?? confirm(toolText("跟随终端目录？", "Follow terminal directory?"),
            entryLabel + "\nOSC host: " + hostname + "\n" + url.path + "\n" + toolText("请确认终端仍在同一主机；嵌套 SSH 的目录不能用于入口主机的 SFTP。", "Confirm that the terminal is on the same host. Nested SSH paths cannot be used for this entry host's SFTP."), accept: toolText("确认同一主机", "Confirm same host"))
        guard accepted, isAvailable, terminalDirectoryProvider?()?.host == hostname else { return }
        confirmedOSCHost = hostname; followedPath = nil; followPath.state = .on
        refreshDirectoryFollow()
    }
    func retryDirectoryFollow() {
        guard followPath.state == .on else { return }
        followFailure = nil; followedPath = nil; manuallyBrowsed = false
        refreshDirectoryFollow()
    }
    func refreshDirectoryFollow() {
        defer { updateFollowPresentation() }
        guard followPath.state == .on, isAvailable, let url = terminalDirectoryProvider?() else { return }
        guard url.host == confirmedOSCHost else {
            followPath.state = .off; followHostChanged = true
            cancelPendingFollow(); confirmedOSCHost = nil; followedPath = nil
            return
        }
        guard url.path != followedPath, pendingFollowPath == nil, !hasActiveJobs, mutationToken == nil,
              followFailure?.path != url.path else { return }
        pendingFollowPath = url.path; followFailure = nil; manuallyBrowsed = false
        navigateToTerminalDirectory(url.path)
    }
    private func cancelPendingFollow() {
        guard pendingFollowPath != nil else { return }
        listingTokens[true]?.1.cancel(); listingTokens.removeValue(forKey: true)
        pendingFollowPath = nil; remotePane.busy = false
        initialRemotePath = remotePane.location.utf8 ?? "."
        if presented, endpoint != nil, isAvailable { navigate(remote: true, path: remotePane.location) }
    }
    private func updateFollowPresentation() {
        let directory = terminalDirectoryProvider?()
        if !isAvailable { followStatus = .unavailable }
        else if followHostChanged { followStatus = .hostChanged }
        else if directory == nil { followStatus = .needsIntegration }
        else if followPath.state != .on { followStatus = .disabled }
        else if hasActiveJobs || mutationToken != nil { followStatus = .waitingForTransfer }
        else if pendingFollowPath != nil { followStatus = .synchronizing }
        else if followFailure != nil { followStatus = .failed }
        else if manuallyBrowsed { followStatus = .waitingForDirectoryChange }
        else { followStatus = .enabled }
        followDetail = entryLabel + "\n" + followStatus.title
            + "\n" + toolText("终端目录：", "Terminal directory: ") + (directory?.absoluteString ?? "—")
            + "\n" + toolText("文件目录：", "File directory: ") + remotePane.location.display
            + "\n" + toolText("仅从终端同步到文件面板。手动浏览文件后，等待下一次终端目录变化；传输期间等待，结束后同步最新目录。", "Follows from terminal to files only. Manual file navigation waits for the next terminal directory change; transfers defer syncing until they finish.")
        if followStatus == .needsIntegration {
            followDetail += "\n" + toolText("请在 SSH 入口主机的 Shell 提示符下启用当前会话的 Shell 集成。", "Enable session-only shell integration at the SSH entry host's shell prompt.")
        }
        if let error = followFailure?.message { followDetail += "\n" + error }
        for button in followButtons { button.title = followStatus.title; button.toolTip = followDetail; button.setAccessibilityLabel(followStatus.title) }
        compactFollowItem?.state = followPath.state
    }
    func refreshAfterTransfer() { if isAvailable { refreshBoth() } }
    private func previewRemoteFile(_ entry: SFTPEntry) {
        guard isAvailable, let endpoint, let path = try? remotePane.location.appending(entry.rawName) else { return }
        let source = session, generation = generation
        let preview = SFTPFilePreviewController(endpoint: endpoint, path: path, isCurrent: { [weak source] in
            source?.canOpenSFTP == true && source?.inputGeneration == generation
        }, edit: { [weak self] in self?.openTextEditor(path) }, download: { [weak self] in self?.enqueueDownloads([path]) })
        preview.present()
    }
    private func createRemoteTextFile() {
        guard isAvailable, let parent = remotePane.window else { return }
        let directory = remotePane.location
        let field = NSTextField(string: "new-file.txt"); field.frame.size = NSSize(width: 440, height: 28)
        field.identifier = .init("Docklark.SFTP.NewFileName")
        field.setAccessibilityLabel(toolText("新文件名", "New file name"))
        let alert = NSAlert(); alert.messageText = toolText("新建远端文件", "New remote file")
        alert.informativeText = entryLabel + "\n" + directory.display
        alert.accessoryView = field; alert.addButton(withTitle: toolText("创建并编辑", "Create and edit")); alert.addButton(withTitle: toolText("取消", "Cancel"))
        alert.beginSheetModal(for: parent) { [weak self] response in
            guard let self, isAvailable, response == .alertFirstButtonReturn, remotePane.location == directory else { return }
            do {
                let name = SFTPName(field.stringValue)
                let path = try directory.appending(name)
                mutate(.createFile(field.stringValue), remote: true) { [weak self] success in if success { self?.openTextEditor(path) } }
            } catch { message(toolText("无法新建文件", "Unable to create file"), error.localizedDescription) }
        }
    }
    private func editRemoteFile(_ entry: SFTPEntry) {
        guard let path = try? remotePane.location.appending(entry.rawName) else { return }
        openTextEditor(path)
    }
    private func openTextEditor(_ path: SFTPRemotePath) {
        guard isAvailable, let endpoint else { return }
        let source = session, generation = generation
        let editor = SFTPTextEditorController(endpoint: endpoint, path: path, isCurrent: { [weak source] in
            source?.canOpenSFTP == true && source?.inputGeneration == generation
        })
        textEditors.add(editor); editor.presentRetained()
    }
    private func browseRemoteTree() {
        guard isAvailable, let endpoint else { return }
        directoryTree?.close()
        directoryTree = SFTPDirectoryTreeController(endpoint: endpoint, isCurrent: { [weak self] in self?.isAvailable == true }, navigate: { [weak self] path in self?.navigate(remote: true, path: path, userInitiated: true) })
        directoryTree?.showWindow(nil); directoryTree?.window?.makeKeyAndOrderFront(nil)
    }
    private lazy var pathFieldEditor: SFTPPathFieldEditor = {
        let editor = SFTPPathFieldEditor(); editor.isFieldEditor = true; return editor
    }()
    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        guard let field = client as? SFTPPathField else { return nil }
        pathFieldEditor.pathField = field; return pathFieldEditor
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        (!hasActiveJobs && mutationToken == nil) || confirm(L10n.text("sftp_browser_window_controller.close_file_transfer_window"), L10n.text("sftp_browser_window_controller.pending_transfers_and_file_operations_in_this_window_will"), accept: L10n.text("sftp_browser_window_controller.cancel_tasks_close"))
    }
    func windowWillClose(_ notification: Notification) {
        RuntimeLog.shared.debug("sftp_ui", "window_closed", fields: ["generation": generation.uuidString])
        closed = true; cancelAll(); monitorTimer?.invalidate(); monitorTimer = nil; onClosed?()
    }
}
