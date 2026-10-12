import AppKit
import Darwin
import SessionCore
import SwiftTerm

/// Exactly one PTY / SSH process belongs to this object. UI focus is not a routing key.
@MainActor
final class SSHSession: NSObject, TerminalViewDelegate, @preconcurrency LocalProcessDelegate {
    let id = UUID()
    let configuration: SSHLaunchConfiguration
    let terminal = TerminalView(frame: NSRect(x: 0, y: 0, width: 1000, height: 560))
    private var process: LocalProcess?
    private(set) var isRunning = false
    var onStatus: ((String) -> Void)?
    var onFinished: (() -> Void)?

    init(configuration: SSHLaunchConfiguration) {
        self.configuration = configuration
        super.init()
        terminal.terminalDelegate = self
        terminal.nativeBackgroundColor = .black
        terminal.nativeForegroundColor = .white
        terminal.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        // Do not let a file drop masquerade as an upload by pasting its local path.
        terminal.unregisterDraggedTypes()
    }

    func start() {
        guard process == nil else { return }
        // All LocalProcess delegate callbacks run on the serial main queue.
        // directDelivery MUST remain false while using a MainActor delegate.
        let child = LocalProcess(delegate: self, dispatchQueue: .main, directDelivery: false)
        process = child
        isRunning = true
        onStatus?("SSH 进程启动中；登录状态以终端提示为准")
        var environment = [
            "TERM=xterm-256color", "LANG=en_US.UTF-8", "LC_CTYPE=en_US.UTF-8",
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)",
            "USER=\(NSUserName())", "LOGNAME=\(NSUserName())"
        ]
        if let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !socket.isEmpty {
            environment.append("SSH_AUTH_SOCK=\(socket)")
        }
        child.startProcess(executable: configuration.executable,
                           args: configuration.arguments, environment: environment)
    }

    func disconnect() {
        guard isRunning else { return }
        onStatus?("正在断开本窗口的 SSH 进程…")
        process?.terminate()
    }

    func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        guard process === source else { return }
        isRunning = false
        onStatus?("启动失败：\(error)")
        process = nil
        onFinished?()
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        guard process === source else { return }
        isRunning = false
        let detail = exitCode.map { "退出码 \($0)" } ?? "进程被终止或退出状态不可用"
        onStatus?("会话已结束（\(detail)）")
        process = nil
        onFinished?()
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        // Raw bytes deliberately remain raw: future ZMODEM routing belongs HERE,
        // before feed(), not after decoding the screen. No transfer detector yet.
        terminal.feed(byteArray: slice)
    }

    func getWindowSize() -> winsize {
        let size = terminal.terminalDimensions
        return winsize(ws_row: UInt16(clamping: max(1, size.rows)),
                       ws_col: UInt16(clamping: max(1, size.cols)),
                       ws_xpixel: 0, ws_ypixel: 0)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        var size = getWindowSize()
        _ = process?.updateWindowSize(&size)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard isRunning else { return }
        process?.send(data: data)
    }

    // Remote titles/directories are untrusted, not proof of the selected JumpServer asset.
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    // User-initiated Cmd+C/Cmd+V is separate from remote clipboard protocols.
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { [] }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
}
