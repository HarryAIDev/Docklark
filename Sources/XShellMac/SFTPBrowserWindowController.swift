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
    func open(_ session: any SFTPBrowserSession) {
        let trace = RuntimeTrace("sftp_ui", "open_window", fields: ["tab": session.id.uuidString,
            "generation": session.inputGeneration.uuidString, "can_open": String(session.canOpenSFTP)])
        defer { trace.finish("returned") }
        guard session.canOpenSFTP else {
            message("当前标签不能打开 SFTP", session.auxiliaryUnavailableReason ?? "当前连接缺少独立 SFTP 通道；请重连。堡垒机菜单内的资产不会自动映射为 SSH 入口，仍可使用原有 rz/sz。")
            return
        }
        if let current = windows[session.id], current.generation == session.inputGeneration, current.isAvailable {
            current.showWindow(nil); current.window?.makeKeyAndOrderFront(nil); return
        }
        windows[session.id]?.window?.close()
        let controller = SFTPBrowserWindowController(session: session)
        let id = session.id
        controller.onClosed = { [weak self, weak controller] in
            if self?.windows[id] === controller { self?.windows.removeValue(forKey: id) }
        }
        windows[id] = controller; controller.present()
    }
}

private typealias SFTPBrowserRequest = SFTPTransferRequest
private enum SFTPBrowserJobState: String, Sendable { case waiting = "等待", running = "传输中", completed = "完成", failed = "失败", cancelled = "已取消" }
private struct SFTPBrowserJob: Sendable {
    let id = UUID()
    let request: SFTPBrowserRequest
    let cancellation = SFTPCancellation()
    var state: SFTPBrowserJobState = .waiting
    var progress: SFTPProgress?
    var started: TimeInterval?
    var detail = ""
}
private enum SFTPBrowserMutation: Sendable {
    case create(String), rename(String, String), remove([SFTPEntry])
    var diagnosticKind: String { switch self { case .create: "create_directory"; case .rename: "rename"; case .remove: "remove" } }
    func run(remote: Bool, directory: String, client: SFTPClient?, cancellation: SFTPCancellation) throws {
        try cancellation.check()
        guard remote == (client != nil) else { throw SFTPError.invalidTarget }
        let local = URL(fileURLWithPath: directory, isDirectory: true)
        switch self {
        case .create(let name):
            if let client { try client.makeDirectory(SFTPPath.join(directory, name)) }
            else { try SFTPLocalBrowser.makeDirectory(name, in: local) }
        case .rename(let old, let new):
            if let client { try client.rename(SFTPPath.join(directory, old), to: SFTPPath.join(directory, new)) }
            else { try SFTPLocalBrowser.rename(old, to: new, in: local) }
        case .remove(let entries):
            for entry in entries {
                try cancellation.check()
                if let client { try client.remove(SFTPPath.join(directory, entry.name), isDirectory: entry.attributes.kind == .directory) }
                else { try SFTPLocalBrowser.remove(entry.name, isDirectory: entry.attributes.kind == .directory, in: local) }
            }
        }
    }
}

/// The window is pinned to one session generation. Switching tabs does not retarget it;
/// disconnecting/reconnecting the originating session invalidates every pending operation.
@MainActor
final class SFTPBrowserWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let generation: UUID
    private let entryLabel: String
    private(set) var endpoint: SFTPEndpoint?
    private(set) var connectionError: String?
    private weak var session: (any SFTPBrowserSession)?
    private let localPane: SFTPFilePane
    private let remotePane: SFTPFilePane
    private let contentController = NSViewController()
    private let fileSplit = NSSplitViewController()
    private let queue = NSTableView()
    private let banner = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let progressBar = NSProgressIndicator()
    private var jobs: [SFTPBrowserJob] = []
    private var selectedJobIDs = Set<UUID>()
    private var updatingQueue = false
    private var listingTokens: [Bool: (UUID, SFTPCancellation)] = [:]
    private var mutationToken: SFTPCancellation?
    private var monitorTimer: Timer?
    private let defaults: UserDefaults
    private(set) var maxConcurrentFiles: Int
    let concurrencyButton = NSPopUpButton(frame: .zero, pullsDown: false)
    private var scheduler: SFTPTransferScheduler?
    private var submittedJobs = Set<UUID>()
    private var activity = SFTPTransferActivity()
    private var queueRefreshScheduled = false
    private var valid = true
    private var closed = false
    private var presented = false
    private var remoteReady = false
    private var localReady = false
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
        let identity = UUID()
        localPane = SFTPFilePane(remote: false, path: NSHomeDirectory(), dragIdentity: identity)
        remotePane = SFTPFilePane(remote: true, path: ".", dragIdentity: identity)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "文件传输 · \(entryLabel) · Docklark"; window.minSize = NSSize(width: 980, height: 620)
        window.isReleasedWhenClosed = false; window.delegate = self; window.tabbingMode = .disallowed
        contentController.view = NSView(frame: NSRect(x: 0, y: 0, width: 1180, height: 740))
        window.contentViewController = contentController
        build(); bind(localPane); bind(remotePane); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(session:)") }
    #if DEBUG
    /// Read-only fixture for composited screenshots. No endpoint, timer or scheduler.
    func showOfflinePreview() {
        let entries = [SFTPEntry(name: "发布包", attributes: .init(permissions: 0o40700)),
            SFTPEntry(name: "server-logs.tar.gz", attributes: .init(size: 240_000_000, permissions: 0o100600)),
            SFTPEntry(name: "release.zip", attributes: .init(size: 180_000_000, permissions: 0o100600)),
            SFTPEntry(name: "配置备份.tar", attributes: .init(size: 96_000_000, permissions: 0o100600))]
        localPane.show(path: "/Users/demo/Desktop", entries: entries)
        remotePane.show(path: "/srv/releases", entries: entries)
        localPane.mayMutate = false; remotePane.mayMutate = false
        window?.title = "文件传输 · 离线界面预览 · Docklark"
        banner.stringValue = "离线界面预览 · 使用示例数据展示并发队列；未连接服务器。"
        maxConcurrentFiles = 3; concurrencyButton.selectItem(at: 2)
        for (index, entry) in entries.dropFirst().enumerated() {
            var job = SFTPBrowserJob(request: .download("/srv/releases/" + entry.name, URL(fileURLWithPath: "/Users/demo/Desktop")))
            job.state = .running; job.started = ProcessInfo.processInfo.systemUptime - 6
            job.progress = SFTPProgress(completedBytes: UInt64(30_000_000 + index * 12_000_000), totalBytes: entry.attributes.size!,
                currentPath: "/srv/releases/" + entry.name, completedFiles: 0, totalFiles: 1)
            jobs.append(job)
        }
        jobs.append(SFTPBrowserJob(request: .download("/srv/releases/next-package.zip", URL(fileURLWithPath: "/Users/demo/Desktop"))))
        activity = .init(activeFiles: 3); updateQueue(); showWindow(nil); window?.makeKeyAndOrderFront(nil)
    }
    #endif
    func present() {
        guard !closed else { return }
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
        guard !presented else { return }; presented = true
        // Paint the window before resolving metadata or starting a subsystem request.
        // Missing/failed channels remain retryable inside this window, not a modal gate.
        remotePane.busy = true; remotePane.mayMutate = false
        Task { @MainActor [weak self] in
            guard let self, self.isAvailable else { self?.checkSession(); return }
            self.navigate(remote: false, path: self.localPane.directory)
            self.connectRemote(path: ".")
        }
        monitorTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSession() }
        }
        if let monitorTimer { RunLoop.main.add(monitorTimer, forMode: .common) }
    }
    private func build() {
        guard let content = window?.contentView else { return }
        banner.stringValue = "SSH 入口：\(entryLabel)  ·  独立 SFTP 通道，不跟随终端中的 cd / ssh / sudo 或跳板机资产菜单。"
        banner.font = .systemFont(ofSize: 12); banner.textColor = .secondaryLabelColor
        fileSplit.splitView.isVertical = true; fileSplit.splitView.dividerStyle = .thin
        for pane in [localPane, remotePane] {
            let controller = NSViewController(); controller.view = pane
            let item = NSSplitViewItem(viewController: controller); item.minimumThickness = 450; item.canCollapse = false
            fileSplit.addSplitViewItem(item)
        }
        contentController.addChild(fileSplit)
        let split = fileSplit.view
        let hidden = NSButton(checkboxWithTitle: "显示隐藏文件", target: self, action: #selector(toggleHidden(_:)))
        let choose = ActionButton("选择文件／文件夹上传…") { [weak self] in self?.chooseUpload() }
        let refresh = ActionButton("刷新两侧") { [weak self] in self?.refreshBoth() }
        let cancel = ActionButton("取消所选") { [weak self] in self?.cancelSelected() }
        let retry = ActionButton("重试所选") { [weak self] in self?.retrySelected() }
        let clear = ActionButton("清理已结束") { [weak self] in
            self?.jobs.removeAll { $0.state != .running && $0.state != .waiting }; self?.updateQueue()
        }
        concurrencyButton.addItems(withTitles: (1...5).map { "并发 \($0) 个" })
        concurrencyButton.selectItem(at: maxConcurrentFiles - 1)
        concurrencyButton.controlSize = .small; concurrencyButton.font = .systemFont(ofSize: 11)
        concurrencyButton.target = self; concurrencyButton.action = #selector(changeConcurrency)
        concurrencyButton.toolTip = "同时传输的文件数量；文件夹内的文件共享此额度，默认 3 个。"
        concurrencyButton.setAccessibilityLabel("同时传输文件数")
        let actions = NSStackView(views: [choose, refresh, hidden, concurrencyButton, cancel, retry, clear]); actions.spacing = 6
        let queueScroll = NSScrollView(); queueScroll.documentView = queue; queueScroll.hasVerticalScroller = true
        queueScroll.borderType = .bezelBorder; queueScroll.autohidesScrollers = true
        queue.delegate = self; queue.dataSource = self; queue.allowsMultipleSelection = true; queue.rowHeight = 24
        queue.usesAlternatingRowBackgroundColors = true; queue.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (id, title, width) in [("name", "任务", 270.0), ("state", "状态", 80.0), ("progress", "进度／大小", 190.0), ("speed", "平均速度", 100.0), ("detail", "路径／结果", 470.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = title; column.width = width; queue.addTableColumn(column)
        }
        queue.setAccessibilityLabel("文件传输队列")
        progressBar.isIndeterminate = false; progressBar.minValue = 0; progressBar.maxValue = 1; progressBar.style = .bar
        detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor; detail.maximumNumberOfLines = 2
        detail.stringValue = "拖拽或双击普通文件可加入队列；目录双击进入。重名不覆盖、不合并；删除仅支持文件和空目录。"
        let root = NSStackView(views: [banner, split, actions, queueScroll, progressBar, detail])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        pin(root, to: content, inset: 10)
        for child in [banner, split, actions, queueScroll, progressBar, detail] { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        queueScroll.heightAnchor.constraint(equalToConstant: 150).isActive = true
        split.heightAnchor.constraint(greaterThanOrEqualToConstant: 310).isActive = true
    }
    private func bind(_ pane: SFTPFilePane) {
        let remote = pane.remote
        pane.onNavigate = { [weak self] path in self?.navigate(remote: remote, path: path) }
        pane.onTransfer = { [weak self] entries in
            guard let self else { return }
            if remote {
                self.enqueueDownloads(entries.compactMap { try? SFTPPath.join(self.remotePane.directory, $0.name) })
            } else {
                self.enqueueUploads(entries.map { URL(fileURLWithPath: self.localPane.directory).appendingPathComponent($0.name) })
            }
        }
        pane.onUpload = { [weak self] in self?.enqueueUploads($0) }
        pane.onDownload = { [weak self] in self?.enqueueDownloads($0) }
        pane.onCreateDirectory = { [weak self] in self?.createDirectory(remote: remote) }
        pane.onRename = { [weak self] in self?.rename($0, remote: remote) }
        pane.onDelete = { [weak self] in self?.delete($0, remote: remote) }
    }
    private func checkSession() {
        guard valid, !closed, !isAvailable else { return }
        RuntimeLog.shared.debug("sftp_ui", "session_invalidated", fields: ["generation": generation.uuidString])
        valid = false; cancelAll()
        banner.stringValue = "原 SSH 连接已结束或重连。此窗口已停用；请从新连接的标签重新打开文件传输，不会自动切换到另一台机器。"
        localPane.available = false; remotePane.available = false
    }
    private func connectRemote(path: String) {
        RuntimeLog.shared.debug("sftp_ui", "resolve_endpoint", fields: ["generation": generation.uuidString,
            "available": String(isAvailable), "has_endpoint": String(endpoint != nil)])
        guard isAvailable else { checkSession(); return }
        connectionError = nil
        guard let endpoint = session?.sftpEndpoint, endpoint.generation == generation else {
            let reason = session?.auxiliaryUnavailableReason ?? "SSH 入口信息暂不可用。"
            connectionError = reason
            RuntimeLog.shared.record(.error, "sftp_ui", "endpoint_unavailable", fields: ["generation": generation.uuidString,
                "session_present": String(session != nil), "can_open": String(session?.canOpenSFTP == true)])
            remotePane.showError(reason + " 点击“刷新”重试；终端连接不受影响。")
            return
        }
        self.endpoint = endpoint
        navigate(remote: true, path: path)
    }
    private func navigate(remote: Bool, path: String) {
        RuntimeLog.shared.debug("sftp_ui", "navigation_requested", fields: ["generation": generation.uuidString,
            "side": remote ? "remote" : "local", "available": String(isAvailable), "has_endpoint": String(endpoint != nil)])
        guard isAvailable else { checkSession(); return }
        if remote, endpoint == nil { connectRemote(path: path); return }
        let pane = remote ? remotePane : localPane
        let requested = path.isEmpty ? (remote ? "." : NSHomeDirectory()) : path
        let path = remote ? requested : (requested as NSString).expandingTildeInPath
        let token = SFTPCancellation(), id = UUID(), endpoint = self.endpoint
        let trace = RuntimeTrace("sftp_ui", "list_directory", fields: ["generation": generation.uuidString,
            "listing_id": id.uuidString, "side": remote ? "remote" : "local",
            "replaces_pending": String(listingTokens[remote] != nil)])
        listingTokens[remote]?.1.cancel(); listingTokens[remote] = (id, token)
        pane.busy = true
        if remote { remoteReady = false; connectionError = nil; remotePane.mayMutate = false } else { localReady = false }
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<(String, [SFTPEntry]), Error>
            do {
                try token.check()
                if remote {
                    guard let endpoint else { throw SFTPError.invalidTarget }
                    let client = try SFTPClient(endpoint: endpoint, cancellation: token); defer { client.close() }
                    let listing = try client.listDirectory(path); result = .success((listing.path, listing.entries))
                } else {
                    let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
                    result = .success((url.path, try SFTPLocalBrowser.list(url)))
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
                    pane.show(path: listing.0, entries: listing.1)
                    if remote {
                        self.remoteReady = true; self.connectionError = nil
                        self.remotePane.mayMutate = !self.hasActiveJobs && self.mutationToken == nil
                    } else { self.localReady = true }
                case .failure(let error):
                    let reason = SFTPPath.display(error.localizedDescription)
                    if remote { self.connectionError = reason }
                    pane.showError(reason + (remote ? " 点击“刷新”重试；终端连接不受影响。" : ""))
                }
            }
        }
    }
    private func refreshBoth() {
        navigate(remote: false, path: localPane.directory); navigate(remote: true, path: remotePane.directory)
    }
    @objc private func toggleHidden(_ button: NSButton) {
        RuntimeLog.shared.debug("sftp_ui", "hidden_files_changed", fields: ["visible": String(button.state == .on), "generation": generation.uuidString])
        localPane.showsHidden = button.state == .on; remotePane.showsHidden = button.state == .on
    }
    private func chooseUpload() {
        guard isAvailable, remoteReady else { message("请先读取远端目录", "远端 SFTP 目录尚未就绪。可点击刷新重试。"); return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = true
        panel.prompt = "加入上传队列"
        let accepted = panel.runModal() == .OK
        RuntimeLog.shared.debug("sftp_ui", "upload_chooser_returned", fields: ["accepted": String(accepted),
            "selected_count": String(accepted ? panel.urls.count : 0), "generation": generation.uuidString])
        if accepted { enqueueUploads(panel.urls) }
    }
    private func enqueueUploads(_ urls: [URL]) {
        RuntimeLog.shared.debug("sftp_ui", "upload_requested", fields: ["items": String(urls.count), "generation": generation.uuidString,
            "available": String(isAvailable), "remote_ready": String(remoteReady), "remote_busy": String(remotePane.busy)])
        guard isAvailable, remoteReady, !remotePane.busy else { return }
        enqueue(urls.map { .upload($0, remotePane.directory) })
    }
    private func enqueueDownloads(_ paths: [String]) {
        RuntimeLog.shared.debug("sftp_ui", "download_requested", fields: ["items": String(paths.count), "generation": generation.uuidString,
            "available": String(isAvailable), "remote_ready": String(remoteReady), "local_ready": String(localReady)])
        guard isAvailable, remoteReady, localReady, !localPane.busy else { return }
        enqueue(paths.map { .download($0, URL(fileURLWithPath: localPane.directory, isDirectory: true)) })
    }
    private func enqueue(_ requests: [SFTPBrowserRequest]) {
        RuntimeLog.shared.debug("sftp_ui", "queue_append", fields: ["generation": generation.uuidString,
            "requested": String(requests.count), "existing": String(jobs.count)])
        guard jobs.count + requests.count <= 200 else { message("队列已满", "最多保留 200 个任务，请先清理已结束任务。"); return }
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
            if jobs[index].started == nil { jobs[index].started = ProcessInfo.processInfo.systemUptime }
            scheduleQueueRefresh()
        case .progress(let id, let progress): receive(progress, for: id)
        case .finished(let id, let result):
            finished(id, result: result.mapError { $0 as any Error })
        case .activity(let value): activity = value; scheduleQueueRefresh()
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
        let allowed = !hasActiveJobs && mutationToken == nil
        localPane.mayMutate = allowed; remotePane.mayMutate = allowed && remoteReady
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
        switch result {
        case .success: jobs[index].state = .completed; jobs[index].detail = "完成（未覆盖已有文件）"
        case .failure(let error):
            jobs[index].state = jobs[index].cancellation.isCancelled ? .cancelled : .failed
            jobs[index].detail = SFTPPath.display(error.localizedDescription)
        }
        updateMutationAvailability(); updateQueue()
        if !hasActiveJobs && isAvailable { refreshBoth() }
        runNext()
    }
    private func cancelSelected() {
        RuntimeLog.shared.debug("sftp_ui", "cancel_selected", fields: ["generation": generation.uuidString, "items": String(queue.selectedRowIndexes.count)])
        for index in queue.selectedRowIndexes where jobs.indices.contains(index) {
            jobs[index].cancellation.cancel(); scheduler?.cancel(jobs[index].id)
            if jobs[index].state == .waiting && !submittedJobs.contains(jobs[index].id) { jobs[index].state = .cancelled }
        }
        updateQueue()
    }
    private func retrySelected() {
        RuntimeLog.shared.debug("sftp_ui", "retry_selected", fields: ["generation": generation.uuidString, "items": String(queue.selectedRowIndexes.count)])
        guard isAvailable else { return }
        let requests = queue.selectedRowIndexes.compactMap { index -> SFTPBrowserRequest? in
            guard jobs.indices.contains(index), jobs[index].state == .failed || jobs[index].state == .cancelled else { return nil }
            return jobs[index].request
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
        let progressing = jobs.compactMap(\.progress)
        let bytes = progressing.reduce(0.0) { $0 + Double($1.completedBytes) }
        let total = progressing.reduce(0.0) { $0 + Double($1.totalBytes) }
        let files = progressing.reduce(0) { $0 + $1.completedFiles }
        let totalFiles = progressing.reduce(0) { $0 + $1.totalFiles }
        progressBar.doubleValue = total > 0 ? min(1, bytes / total) : (hasActiveJobs ? 0 : (jobs.last?.state == .completed ? 1 : 0))
        if hasActiveJobs {
            let now = ProcessInfo.processInfo.systemUptime
            let speed = jobs.filter { $0.state == .running }.reduce(0.0) {
                $0 + Double($1.progress?.completedBytes ?? 0) / max(0.1, now - ($1.started ?? now))
            }
            let speedBytes = UInt64(min(speed, Double(Int64.max)))
            let waiting = jobs.filter { $0.state == .waiting }.count
            let limited = activity.limit < activity.requestedLimit ? "（设置 \(activity.requestedLimit)，通道受限）" : ""
            detail.stringValue = "正在传输 \(activity.activeFiles)/\(activity.limit)\(limited) · 准备 \(activity.preparing) · 等待 \(waiting) · 总速度 \(SFTPFilePane.bytes(speedBytes))/s · \(files)/\(totalFiles) 个文件"
            if let index = queue.selectedRowIndexes.first, jobs.indices.contains(index), let progress = jobs[index].progress {
                detail.stringValue += "\n" + SFTPPath.display(progress.currentPath)
            }
        } else {
            detail.stringValue = jobs.last?.detail ?? "就绪 · 重名不覆盖、不合并；目录包含链接或特殊文件时拒绝整项传输。"
        }
        detail.toolTip = detail.stringValue
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updatingQueue else { return }
        selectedJobIDs = Set(queue.selectedRowIndexes.compactMap { jobs.indices.contains($0) ? jobs[$0].id : nil })
    }
    func numberOfRows(in tableView: NSTableView) -> Int { jobs.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard jobs.indices.contains(row) else { return nil }
        let job = jobs[row], field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 11); field.lineBreakMode = .byTruncatingMiddle
        switch tableColumn?.identifier.rawValue {
        case "name": field.stringValue = SFTPPath.display(job.request.name)
        case "state": field.stringValue = job.state.rawValue
        case "progress":
            if let progress = job.progress {
                let percent = job.state == .completed ? 100 : Int(progress.fraction * 100)
                field.stringValue = "\(percent)% · \(SFTPFilePane.bytes(progress.completedBytes))/\(SFTPFilePane.bytes(progress.totalBytes))"
            } else { field.stringValue = job.state == .running ? "准备中…" : (job.state == .completed ? "100%" : "—") }
        case "speed":
            if job.state == .running, let progress = job.progress, let started = job.started {
                let elapsed = max(0.1, ProcessInfo.processInfo.systemUptime - started)
                field.stringValue = SFTPFilePane.bytes(UInt64(Double(progress.completedBytes) / elapsed)) + "/s"
            } else { field.stringValue = "—" }
        case "detail": field.stringValue = job.detail.isEmpty ? SFTPPath.display(job.request.description) : job.detail
        default: break
        }
        field.toolTip = SFTPPath.display(job.request.description) + (job.detail.isEmpty ? "" : "\n" + job.detail); return field
    }
    private func askName(_ title: String, initial: String = "") -> String? {
        let input = NSTextField(string: initial); input.frame.size = NSSize(width: 360, height: 26)
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = "只填写一个名称，不能包含 /；已有目标不会被覆盖。"
        alert.accessoryView = input; alert.addButton(withTitle: "确定"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        do { try SFTPPath.validateName(input.stringValue); return input.stringValue }
        catch { message("名称无效", error.localizedDescription); return nil }
    }
    private func createDirectory(remote: Bool) {
        guard let name = askName("新建\(remote ? "远端" : "本地")文件夹") else { return }
        mutate(.create(name), remote: remote)
    }
    private func rename(_ entry: SFTPEntry, remote: Bool) {
        guard let name = askName("重命名\(remote ? "远端" : "本地")项目", initial: entry.name), name != entry.name else { return }
        mutate(.rename(entry.name, name), remote: remote)
    }
    private func delete(_ entries: [SFTPEntry], remote: Bool) {
        guard !entries.isEmpty else { return }
        let pane = remote ? remotePane : localPane
        let target = (remote ? entryLabel + "：" : "本地：") + pane.directory
        let names = entries.prefix(12).map { SFTPPath.display($0.name) }.joined(separator: "\n")
        guard confirm("永久删除 \(entries.count) 项？", "\(target)\n\(names)\n不移入废纸篓，不递归删除非空目录。", accept: "删除") else { return }
        mutate(.remove(entries), remote: remote)
    }
    private func mutate(_ operation: SFTPBrowserMutation, remote: Bool) {
        let trace = RuntimeTrace("sftp_ui", "file_mutation", fields: ["generation": generation.uuidString,
            "side": remote ? "remote" : "local", "operation": operation.diagnosticKind,
            "available": String(isAvailable), "jobs_active": String(hasActiveJobs)])
        guard isAvailable, !hasActiveJobs, mutationToken == nil else {
            trace.finish("blocked"); message("暂不能修改文件", "请等待当前传输／文件操作结束。"); return
        }
        let pane = remote ? remotePane : localPane
        guard !pane.busy, remote ? remoteReady : localReady else { trace.finish("pane_not_ready"); return }
        let directory = pane.directory, endpoint = self.endpoint, token = SFTPCancellation()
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
                if case .failure(let error) = result, self.isAvailable { message("文件操作未完成", error.localizedDescription) }
                self.refreshBoth(); self.runNext()
            }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        (!hasActiveJobs && mutationToken == nil) || confirm("关闭文件传输窗口？", "将取消本窗口待处理的传输／文件操作。终端不会断开；已完成的文件操作保留，远端可能留下 .docklark-*.part 临时文件。", accept: "取消任务并关闭")
    }
    func windowWillClose(_ notification: Notification) {
        RuntimeLog.shared.debug("sftp_ui", "window_closed", fields: ["generation": generation.uuidString])
        closed = true; cancelAll(); monitorTimer?.invalidate(); monitorTimer = nil; onClosed?()
    }
}
