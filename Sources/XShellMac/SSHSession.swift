import AppKit
import Darwin
import SessionCore
import SwiftTerm

/// A stable object owns a PTY, terminal, transfer engine and FIFO writer. Never route by focus.
@MainActor
final class SSHSession: NSObject, TerminalViewDelegate, @preconcurrency LocalProcessDelegate {
    let id = UUID()
    let profile: ConnectionProfile
    let configuration: SSHLaunchConfiguration
    let terminal = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 1100, height: 650))
    let view = FileDropView(frame: NSRect(x: 0, y: 0, width: 1100, height: 650))
    weak var ownerWindow: NSWindow?
    var displayName: String
    private var process: LocalProcess?
    private var askPassContext: SSHAskPassContext?
    private let transfer = ZModemTransfer()
    private var timer: Timer?
    private var outgoing: [[UInt8]] = []
    private var queuedBytes = 0
    private var writing = false
    private var generation = UUID()
    private var disconnecting = false
    private var chooser: NSOpenPanel?
    private var destination: URL?
    private var lastProgressUpdate: TimeInterval = 0
    private(set) var transferState = TransferPresentation()
    private(set) var transferWindow: TransferWindowController?
    var approveTransferCancellation: (() -> Bool)?
    private(set) var isRunning = false
    private(set) var statusText = "未连接"
    var transferText: String { transferState.message + (transferState.notice.map { " · " + $0 } ?? "") }
    var transferFraction: Double { transferState.fraction }
    var shellConfirmed = false
    var onChanged: (() -> Void)?
    var onOutputChanged: (() -> Void)?
    var onFinished: (() -> Void)?
    var isTransferring: Bool { isRunning && !disconnecting && transfer.isBusy && !transfer.hasFailed }
    var canAcceptInput: Bool { isRunning && !disconnecting && !transfer.isBusy }
    var canSendCommands: Bool { isRunning && !disconnecting && !transfer.isBusy && shellConfirmed }
    var isClosing: Bool { disconnecting }

    init(profile: ConnectionProfile) throws {
        self.profile = profile; configuration = try profile.configuration(); displayName = profile.name
        super.init()
        terminal.colorSchemeOverride = profile.terminalColorScheme
        view.wantsLayer = true; view.layer?.backgroundColor = terminal.nativeBackgroundColor.cgColor
        terminal.onAppearanceChanged = { [weak self] color in
            self?.view.layer?.backgroundColor = color.cgColor; self?.onChanged?()
        }
        terminal.terminalDelegate = self
        terminal.notifyUpdateChanges = true
        terminal.canPaste = { [weak self] in self?.canAcceptInput == true }
        terminal.canUpload = { [weak self] in self?.canAcceptInput == true }
        terminal.canReconnect = { [weak self] in self?.isClosing == false }
        terminal.canDisconnect = { [weak self] in self?.isRunning == true && self?.isClosing == false }
        terminal.sessionLabel = { [weak self] in self?.displayName ?? "当前会话" }
        terminal.onUpload = { [weak self] in self?.requestUpload() }
        terminal.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        terminal.unregisterDraggedTypes()
        terminal.frame = view.bounds; terminal.autoresizingMask = [.width, .height]
        view.addSubview(terminal)
        view.onFiles = { [weak self] urls in self?.requestUpload(urls: urls) }
        transfer.onTerminal = { [weak self] bytes in
            guard let self, !self.disconnecting else { return }
            self.terminal.feed(byteArray: bytes[...]); self.onOutputChanged?()
        }
        transfer.onWire = { [weak self] bytes in self?.enqueue(bytes) }
        transfer.onEvent = { [weak self] event in self?.handleTransfer(event) }
    }
    func start() {
        guard process == nil, !isRunning else { return }
        do {
            if configuration.authentication == .password { askPassContext = try SSHAskPassContext(profile: profile) }
        } catch {
            updateStatus("无法准备图形认证")
            message("未启动 SSH 连接", error.localizedDescription); return
        }
        let child = LocalProcess(delegate: self, dispatchQueue: .main, directDelivery: false)
        process = child; isRunning = true; disconnecting = false
        updateStatus("SSH 进程运行中；登录及目标主机以终端为准")
        var environment = [
            "TERM=xterm-256color", "LANG=en_US.UTF-8", "LC_CTYPE=en_US.UTF-8",
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)",
            "USER=\(NSUserName())", "LOGNAME=\(NSUserName())"
        ]
        if let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !socket.isEmpty { environment.append("SSH_AUTH_SOCK=\(socket)") }
        environment += askPassContext?.environment ?? []
        timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.transfer.tick() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        child.startProcess(executable: configuration.executable, args: configuration.arguments, environment: environment)
    }
    func disconnect() {
        guard isRunning, !disconnecting else { return }
        interruptTransfer("SSH 已断开，文件传输已停止。")
        disconnecting = true; shellConfirmed = false; generation = UUID()
        askPassContext?.close(); askPassContext = nil
        outgoing = []; queuedBytes = 0; writing = false
        dismissChooser()
        timer?.invalidate(); timer = nil; transfer.connectionClosed()
        updateStatus("正在断开本标签的 SSH 进程…")
        process?.terminate()
    }
    func sendCommand(_ text: String, execute: Bool) {
        guard canSendCommands else { message("暂不能发送命令", "请先完成登录、进入目标主机 shell，并勾选“已进入 Shell”；传输期间禁止发送命令。"); return }
        do {
            try QuickCommand(name: "发送", text: text, mode: execute ? .execute : .send).validate()
            // Explicit command sending is one FIFO write; do not race an asynchronous paste
            // callback against a separately queued Return. Multi-line execute is intentional.
            enqueue(Array(text.utf8) + (execute ? [13] : []))
            ownerWindow?.makeFirstResponder(terminal)
        } catch { message("命令未发送", error.localizedDescription) }
    }
    private func enqueue(_ bytes: [UInt8]) {
        guard isRunning, !disconnecting, !bytes.isEmpty else { return }
        guard queuedBytes + bytes.count <= 512 * 1024 else {
            interruptTransfer("发送队列超限，已停止连接。"); disconnect(); return
        }
        outgoing.append(bytes); queuedBytes += bytes.count; pumpWriter()
    }
    private func pumpWriter() {
        guard !writing, !outgoing.isEmpty, let process, isRunning, !disconnecting else { return }
        writing = true
        let bytes = outgoing[0], ticket = generation
        process.send(data: bytes[...]) { [weak self] result in
            Task { @MainActor in
                guard let self, self.generation == ticket else { return }
                if !self.outgoing.isEmpty { self.queuedBytes -= self.outgoing.removeFirst().count }
                self.writing = false
                switch result {
                case .success: self.pumpWriter()
                case .failure:
                    self.interruptTransfer("写入 SSH 通道失败，连接已停止。"); self.disconnect()
                }
            }
        }
    }
    func requestUpload(urls: [URL]? = nil) {
        guard isRunning, !disconnecting, !transfer.isBusy else { message("不能开始上传", "请选择正常运行、没有传输任务的会话。"); return }
        if let urls { confirmUpload(urls); return }
        guard let ownerWindow, ownerWindow.attachedSheet == nil else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.message = "选择上传文件；接下来确认当前目标主机及目录。"
        chooser = panel
        panel.beginSheetModal(for: ownerWindow) { [weak self] result in
            guard let self, self.chooser === panel else { return }
            self.chooser = nil
            if result == .OK { self.confirmUpload(panel.urls) }
        }
    }
    private func confirmUpload(_ urls: [URL]) {
        guard isRunning, !disconnecting, !transfer.isBusy else { return }
        guard urls.count <= TransferLimits.fileCount else { message("文件过多", "每批最多 256 个普通文件。"); return }
        let names = urls.prefix(5).map(\.lastPathComponent).joined(separator: "\n")
        guard confirm("上传到“\(displayName)”？",
            "入口：\(configuration.endpointLabel)\n\(names)\n共 \(urls.count) 个文件。\n\n请确认终端已进入目标服务器 shell 且当前目录可写，不是 JumpServer 菜单、密码提示或编辑器。将向此会话发送 rz -E；实际目标和目录以终端为准。",
            accept: "确认并上传") else { return }
        guard isRunning, !disconnecting, !transfer.isBusy else { return }
        do {
            let files = try urls.map { try UploadFile(url: $0) }
            try transfer.prepareUpload(files)
            rememberUploadFiles(urls, files: files)
            enqueue(Array("rz -E\r".utf8))
        } catch { message("未开始上传", error.localizedDescription) }
    }
    @discardableResult
    func cancelTransfer() -> Bool {
        guard isTransferring else { return false }
        let batch = transferState.batchID
        let approved = approveTransferCancellation?() ?? confirm("取消传输并断开“\(displayName)”？", "为防止剩余文件数据被当成命令，取消会断开这个标签。其他标签和窗口不受影响。", accept: "取消并断开")
        guard approved, isTransferring, transferState.batchID == batch else { return false }
        transferState.cancel(); transfer.cancel(); return true
    }
    private func handleTransfer(_ event: ZTransferEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        transferState.consume(event, at: now)
        switch event {
        case let .started(upload):
            destination = nil; lastProgressUpdate = 0
            if !upload { transferState.localDirectory = nil }
            publishTransfer()
        case .chooseUpload: selectFilesForRemoteRequest()
        case let .offer(offer): selectDestination(offer)
        case let .progress(_, bytes, total):
            if transferState.upload {
                if let url = transfer.currentUploadURL { transferState.localDirectory = url.deletingLastPathComponent() }
            }
            if now - lastProgressUpdate < 0.08 && bytes < total { return }
            lastProgressUpdate = now
        case .completionNotice, .saved: break
        case .completed: destination = nil
        case .failed: disconnect()
        }
        publishTransfer(); onChanged?()
    }
    private func publishTransfer() {
        guard transferState.phase != .idle else { return }
        if transferWindow == nil {
            let controller = TransferWindowController(sessionName: { [weak self] in self?.displayName ?? "已关闭的会话" })
            controller.onCancel = { [weak self] in self?.cancelTransfer() ?? false }
            transferWindow = controller
        }
        transferWindow?.update(transferState, ownerWindow: ownerWindow)
    }
    private func interruptTransfer(_ reason: String) {
        guard transferState.isActive else { return }
        transferState.interrupt(reason); publishTransfer()
    }
    private func dismissChooser() {
        let panel = chooser; chooser = nil; panel?.cancel(nil)
    }
    private func rememberUploadFiles(_ urls: [URL], files: [UploadFile]) {
        if let first = files.first {
            transferState.beginFile(name: first.name, size: first.size, at: ProcessInfo.processInfo.systemUptime)
            transferState.localDirectory = urls.first?.deletingLastPathComponent()
        }
        publishTransfer()
    }
    private func selectFilesForRemoteRequest() {
        guard let transferHost = transferWindow?.window, transferHost.attachedSheet == nil else { transfer.cancel(reason: "无法打开文件选择窗口。"); return }
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "“\(displayName)”请求接收文件。只发送你在此明确选择的文件。取消会断开本会话。"
        chooser = panel
        panel.beginSheetModal(for: transferHost) { [weak self] result in
            guard let self, self.chooser === panel else { return }; self.chooser = nil
            guard self.isTransferring else { return }
            guard result == .OK else { self.transferState.cancel(); self.transfer.cancel(); return }
            do {
                let files = try panel.urls.map { try UploadFile(url: $0) }
                self.rememberUploadFiles(panel.urls, files: files); try self.transfer.selectUpload(files)
            }
            catch { self.transfer.cancel(reason: error.localizedDescription) }
        }
    }
    private func selectDestination(_ offer: ZOffer) {
        if let destination {
            do { try transfer.acceptDownload(in: destination) }
            catch { transfer.cancel(reason: error.localizedDescription) }
            return
        }
        publishTransfer()
        guard let transferHost = transferWindow?.window, transferHost.attachedSheet == nil else { transfer.cancel(reason: "无法打开保存位置选择窗口。"); return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false; panel.prompt = "接收此批文件"
        panel.message = "来自“\(displayName)”：\(offer.name)，\(ByteCountFormatter.string(fromByteCount: offer.size, countStyle: .file))。\n选择本次 sz 批次的保存目录，后续文件保存到同一目录。同名文件自动改名，不覆盖；不会自动打开文件。取消会断开此会话。"
        chooser = panel
        panel.beginSheetModal(for: transferHost) { [weak self] result in
            guard let self, self.chooser === panel else { return }; self.chooser = nil
            guard self.isTransferring else { return }
            guard result == .OK, let url = panel.url else { self.transferState.cancel(); self.transfer.cancel(); return }
            do {
                self.destination = url; self.transferState.localDirectory = url; self.publishTransfer()
                try self.transfer.acceptDownload(in: url)
            }
            catch { self.transfer.cancel(reason: error.localizedDescription) }
        }
    }
    private func updateStatus(_ value: String) { statusText = value; onChanged?() }
    func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        guard process === source else { return }; ended("启动失败：\(error)")
    }
    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        guard process === source else { return }
        ended("已断开（\(exitCode.map { "退出码 \($0)" } ?? "进程被终止")）")
    }
    private func ended(_ detail: String) {
        interruptTransfer(detail + "；文件传输已停止。")
        askPassContext?.close(); askPassContext = nil
        isRunning = false; disconnecting = false; shellConfirmed = false; generation = UUID()
        outgoing = []; queuedBytes = 0; writing = false
        dismissChooser(); timer?.invalidate(); timer = nil
        transfer.connectionClosed(); process = nil; updateStatus(detail); onFinished?()
    }
    func dataReceived(slice: ArraySlice<UInt8>) { if !disconnecting { transfer.consume(Array(slice)) } }
    func getWindowSize() -> winsize {
        let size = terminal.terminalDimensions
        return winsize(ws_row: UInt16(clamping: max(1, size.rows)), ws_col: UInt16(clamping: max(1, size.cols)), ws_xpixel: 0, ws_ypixel: 0)
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        var size = getWindowSize(); _ = process?.updateWindowSize(&size); onChanged?(); onOutputChanged?()
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        // Including terminal paste/control sequences: no ordinary input enters a transfer.
        guard !transfer.isBusy else { return }; enqueue(Array(data))
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { onOutputChanged?() }
    func bell(source: TerminalView) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { [] }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
}
