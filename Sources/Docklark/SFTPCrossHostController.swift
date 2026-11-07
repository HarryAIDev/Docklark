import AppKit
import SessionCore

@MainActor
final class SFTPCrossHostController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = SFTPCrossHostController()

    @MainActor private struct Job {
        let id = UUID()
        weak var source: (any SFTPBrowserSession)?
        weak var target: (any SFTPBrowserSession)?
        let sourceLabel: String
        let targetLabel: String
        let sourceEndpoint: SFTPEndpoint
        let targetEndpoint: SFTPEndpoint
        let path: SFTPRemotePath
        let directory: SFTPRemotePath
        var token = SFTPCancellation()
        var state = SFTPBrowserJobState.waiting
        var progress: SFTPProgress?
        var timing = SFTPTransferTiming()
        var detail = ""
        var isCurrent: Bool {
            source?.canOpenSFTP == true && target?.canOpenSFTP == true &&
                source?.inputGeneration == sourceEndpoint.generation && target?.inputGeneration == targetEndpoint.generation
        }
    }

    private var jobs: [Job] = []
    private var running: UUID?
    private var timer: Timer?
    private let table = NSTableView()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private var cancelButton: NSButton!
    private var retryButton: NSButton!
    private var picker: SFTPCrossHostPicker?
    var transferRows: [(key: String, values: [String])] {
        jobs.map { ($0.id.uuidString, [$0.sourceLabel + " → " + $0.targetLabel, $0.path.lastName?.display ?? "", $0.state.title + " · " + $0.detail]) }
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 530), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = toolText("跨主机传输", "Cross-host transfers")
        window.minSize = NSSize(width: 680, height: 380)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 32
        table.style = .fullWidth
        table.identifier = .init("Docklark.SFTP.CrossHostQueue")
        for (id, title, width) in [("name", toolText("文件", "File"), 160.0), ("source", toolText("源主机", "Source host"), 190.0), ("target", toolText("目标主机", "Destination host"), 190.0), ("state", toolText("状态", "State"), 90.0), ("progress", toolText("进度", "Progress"), 180.0), ("speed", toolText("平均速度", "Average speed"), 100.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        cancelButton = ActionButton(toolText("取消所选", "Cancel selected")) { [weak self] in self?.cancelSelected() }
        retryButton = ActionButton(toolText("重试所选", "Retry selected")) { [weak self] in self?.retrySelected() }
        let clear = ActionButton(toolText("清除已结束任务", "Clear finished")) { [weak self] in
            self?.jobs.removeAll { !$0.state.isActive }
            self?.render()
        }
        let actions = NSStackView(views: [cancelButton!, retryButton!, clear])
        actions.spacing = 8
        detail.font = .systemFont(ofSize: 11)
        detail.isSelectable = true
        detail.maximumNumberOfLines = 5
        let root = NSStackView(views: [scroll, detail, actions])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        for view in root.arrangedSubviews { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: window.contentView!, inset: 12)
    }
    required init?(coder: NSCoder) { fatalError("Use shared") }

    func choose(source: any SFTPBrowserSession, paths: [SFTPRemotePath], parent: NSWindow) {
        guard !paths.isEmpty, source.canOpenSFTP, picker == nil else { return }
        let targets = SessionMoveCoordinator.shared.registeredWorkspaces.flatMap(\.sessions).filter { $0.id != source.id && $0.canOpenSFTP }
        guard !targets.isEmpty else {
            message(toolText("请先连接目标主机", "Connect the destination first"))
            return
        }
        let picker = SFTPCrossHostPicker(source: source, paths: paths, targets: targets)
        self.picker = picker
        picker.present(parent: parent) { [weak self] choice in
            guard let self else { return }
            self.picker = nil
            guard let (target, directory) = choice, let from = source.sftpEndpoint, let to = target.sftpEndpoint else { return }
            guard jobs.count + paths.count <= 200 else {
                message(toolText("传输任务已满，请先清除已结束任务。", "Transfer queue is full. Clear finished tasks."))
                return
            }
            jobs += paths.map { Job(source: source, target: target, sourceLabel: source.endpointLabel, targetLabel: target.endpointLabel, sourceEndpoint: from, targetEndpoint: to, path: $0, directory: directory) }
            presentTransfers()
            render()
            advance()
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.checkConnections() }
                }
            }
        }
    }

    private func checkConnections() {
        var changed = false
        for index in jobs.indices where jobs[index].state.isActive && !jobs[index].isCurrent && !jobs[index].token.isCancelled {
            jobs[index].token.cancel()
            jobs[index].detail = toolText("连接已断开或重连", "Connection ended or reconnected")
            if jobs[index].state == .waiting { jobs[index].state = .cancelled }
            changed = true
        }
        if changed { render(); if running == nil { advance() } }
    }
    private func advance() {
        guard running == nil, let index = jobs.firstIndex(where: { $0.state == .waiting }) else { render(); return }
        guard jobs[index].isCurrent else {
            jobs[index].state = .cancelled
            advance()
            return
        }
        let job = jobs[index]
        let from = job.sourceEndpoint
        let to = job.targetEndpoint
        let path = job.path
        let directory = job.directory
        let token = job.token
        let id = job.id
        running = id
        jobs[index].state = .running
        jobs[index].timing.start(at: ProcessInfo.processInfo.systemUptime)
        render()
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { () -> SFTPRemotePath in
                let source = try SFTPClient(endpoint: from, cancellation: token)
                defer { source.close() }
                let target = try SFTPClient(endpoint: to, cancellation: token)
                defer { target.close() }
                let resolvedDirectory = try target.realPath(directory)
                if from.host == to.host && from.port == to.port {
                    let sourcePath = try source.realPath(path)
                    if resolvedDirectory == sourcePath || resolvedDirectory.rawBytes.starts(with: sourcePath.rawBytes + Data([47])) { throw SFTPError.invalidTarget }
                }
                return try SFTPCrossHostTransfer.copy(source: source, destination: target, path: path, to: resolvedDirectory, cancellation: token) { progress in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let index = jobs.firstIndex(where: { $0.id == id }) else { return }
                        jobs[index].progress = progress
                        render()
                    }
                }
            }}.value
            guard let self, let index = jobs.firstIndex(where: { $0.id == id }) else { return }
            running = nil
            jobs[index].timing.finish(at: ProcessInfo.processInfo.systemUptime)
            switch result {
            case .success(let path):
                jobs[index].state = .completed
                jobs[index].detail = path.display
            case .failure(let error):
                jobs[index].state = token.isCancelled ? .cancelled : .failed
                jobs[index].detail = error.localizedDescription
            }
            SFTPBrowserCoordinator.shared.refresh(job.target?.id)
            SFTPBrowserCoordinator.shared.refresh(job.source?.id)
            render()
            advance()
        }
    }

    private func render() {
        let selectedID = jobs.indices.contains(table.selectedRow) ? jobs[table.selectedRow].id : nil
        table.reloadData()
        if let selectedID, let index = jobs.firstIndex(where: { $0.id == selectedID }) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        updateSelection()
    }
    private func updateSelection() {
        guard jobs.indices.contains(table.selectedRow) else {
            cancelButton.isEnabled = false
            retryButton.isEnabled = false
            detail.stringValue = ""
            return
        }
        let job = jobs[table.selectedRow]
        cancelButton.isEnabled = job.state.isActive
        retryButton.isEnabled = [.failed, .cancelled].contains(job.state) && job.isCurrent
        detail.stringValue = job.path.display + "\n" + job.sourceLabel + " → " + job.targetLabel + "\n" + job.directory.display + "\n" + job.detail
    }
    private func cancelSelected() {
        guard jobs.indices.contains(table.selectedRow) else { return }
        let index = table.selectedRow
        jobs[index].token.cancel()
        if jobs[index].state == .waiting { jobs[index].state = .cancelled }
        render()
        advance()
    }
    private func retrySelected() {
        guard jobs.indices.contains(table.selectedRow), jobs[table.selectedRow].isCurrent else { return }
        let index = table.selectedRow
        guard [.failed, .cancelled].contains(jobs[index].state) else { return }
        jobs[index].token = SFTPCancellation()
        jobs[index].progress = nil
        jobs[index].timing = SFTPTransferTiming()
        jobs[index].state = .waiting
        jobs[index].detail = ""
        render()
        advance()
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateSelection() }
    func numberOfRows(in tableView: NSTableView) -> Int { jobs.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let job = jobs[row]
        if column?.identifier.rawValue == "progress" {
            let cell = SFTPProgressCell(frame: .zero)
            cell.configure(title: job.progress.map { MetricFormat.bytes($0.completedBytes) + " / " + MetricFormat.bytes($0.totalBytes) } ?? "—", fraction: job.state == .completed ? 1 : job.progress?.fraction)
            return cell
        }
        let value: String
        switch column?.identifier.rawValue {
        case "name": value = job.path.lastName?.display ?? ""
        case "source": value = job.sourceLabel
        case "target": value = job.targetLabel
        case "state": value = job.state.title
        default: value = MetricFormat.rate(job.progress.flatMap { progress in job.timing.bytesPerSecond(bytes: progress.completedBytes, at: ProcessInfo.processInfo.systemUptime).map { Double($0) } })
        }
        let field = NSTextField(labelWithString: value)
        field.font = .systemFont(ofSize: 12)
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = value
        return field
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard jobs.contains(where: { $0.state.isActive }) else { return true }
        return confirm(toolText("取消跨主机传输并关闭？", "Cancel transfers and close?"), toolText("进行中的任务将停止。", "Active tasks will stop."), accept: toolText("取消并关闭", "Cancel and close"))
    }
    func windowWillClose(_ notification: Notification) {
        for index in jobs.indices {
            jobs[index].token.cancel()
            if jobs[index].state == .waiting { jobs[index].state = .cancelled }
        }
        timer?.invalidate()
        timer = nil
    }
    func contains(_ id: UUID) -> Bool { jobs.contains { $0.id == id } }
    func presentTransfers() { showWindow(nil); window?.makeKeyAndOrderFront(nil) }
}

@MainActor
private final class SFTPCrossHostPicker: NSObject {
    private let source: any SFTPBrowserSession
    private let paths: [SFTPRemotePath]
    private let targets: [SSHSession]
    private let generations: [UUID: UUID]
    private let picker = NSPopUpButton()
    private let directory = NSTextField()
    private var bytePath: SFTPRemotePath?
    private var selected: SSHSession? { targets.first { $0.id == picker.selectedItem?.representedObject as? UUID } }
    init(source: any SFTPBrowserSession, paths: [SFTPRemotePath], targets: [SSHSession]) { self.source = source; self.paths = paths; self.targets = targets; generations = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.inputGeneration) }) }
    func present(parent: NSWindow, completion: @escaping ((SSHSession, SFTPRemotePath)?) -> Void) {
        let generation = source.inputGeneration
        for target in targets {
            let item = NSMenuItem(title: target.displayName + " · " + target.endpointLabel, action: nil, keyEquivalent: ""); item.representedObject = target.id; picker.menu?.addItem(item)
        }
        picker.target = self; picker.action = #selector(changed); changed()
        directory.setAccessibilityLabel(toolText("目标目录", "Destination folder"))
        let browse = ActionButton(toolText("打开目标文件窗口", "Open destination browser")) { [weak self] in guard let target = self?.selected else { return }; SFTPBrowserCoordinator.shared.open(target) }
        let use = ActionButton(toolText("使用目标窗口目录", "Use browser folder")) { [weak self] in
            guard let self, let selected, let path = SFTPBrowserCoordinator.shared.verifiedDirectory(for: selected) else { return }
            bytePath = path; directory.stringValue = path.display
        }
        let summary = NSTextField(wrappingLabelWithString: source.endpointLabel + " · \(paths.count)" + "\n" + paths.prefix(8).map(\.display).joined(separator: "\n"))
        let hint = NSTextField(wrappingLabelWithString: toolText("目标目录填绝对路径或 .（登录目录）。同名项目自动编号。", "Enter an absolute folder or . for the login folder. Conflicting names are numbered."))
        let root = NSStackView(views: [summary, picker, directory, NSStackView(views: [browse, use]), hint]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 10
        root.frame.size = NSSize(width: 580, height: 220)
        for view in root.arrangedSubviews { view.widthAnchor.constraint(equalToConstant: 580).isActive = true }
        let alert = NSAlert(); alert.messageText = toolText("复制到其他主机", "Copy to another host"); alert.accessoryView = root
        alert.addButton(withTitle: toolText("开始传输", "Start transfer")); alert.addButton(withTitle: toolText("取消", "Cancel"))
        alert.beginSheetModal(for: parent) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn, source.canOpenSFTP, source.inputGeneration == generation, let selected, selected.canOpenSFTP, generations[selected.id] == selected.inputGeneration else { completion(nil); return }
            let path = bytePath.flatMap { $0.display == directory.stringValue ? $0 : nil } ?? SFTPRemotePath(directory.stringValue)
            completion((selected, path))
        }
    }
    @objc private func changed() {
        bytePath = selected.flatMap { SFTPBrowserCoordinator.shared.verifiedDirectory(for: $0) }
        directory.stringValue = bytePath?.display ?? "."
    }
}
