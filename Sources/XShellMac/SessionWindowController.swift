import AppKit
import SessionCore

@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    private let kind = NSPopUpButton(frame: .zero, pullsDown: false)
    private let host = NSTextField(string: "")
    private let port = NSTextField(string: "22")
    private let username = NSTextField(string: "")
    private let identity = NSTextField(string: "")
    private let status = NSTextField(labelWithString: "未连接")
    private let terminalContainer = NSView()
    private var connectButton: NSButton!
    private var disconnectButton: NSButton!
    private var keyButton: NSButton!
    private(set) var session: SSHSession?
    private var closeAfterExit = false
    var onClosed: (() -> Void)?
    var onSessionChanged: (() -> Void)?
    var hasRunningSession: Bool { session?.isRunning == true }

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "XShellMac · 连接原型"
        window.minSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        buildInterface()
        window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init()") }

    private func buildInterface() {
        guard let content = window?.contentView else { return }
        kind.addItems(withTitles: ["JumpServer SSH 入口", "直连 SSH"])
        host.placeholderString = "堡垒机 SSH 地址或服务器地址（不含端口）"
        username.placeholderString = "SSH 登录用户名"
        identity.placeholderString = "可选：选择本机私钥；密码在终端中输入"
        identity.isEditable = false
        host.widthAnchor.constraint(greaterThanOrEqualToConstant: 350).isActive = true
        port.widthAnchor.constraint(equalToConstant: 90).isActive = true
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "连接方式"), kind],
            [NSTextField(labelWithString: "主机地址"), host],
            [NSTextField(labelWithString: "SSH 端口"), port],
            [NSTextField(labelWithString: "用户名"), username],
            [NSTextField(labelWithString: "私钥"), identity]
        ])
        grid.rowSpacing = 7
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        connectButton = NSButton(title: "连接", target: self, action: #selector(connect))
        disconnectButton = NSButton(title: "断开", target: self, action: #selector(disconnect))
        disconnectButton.isEnabled = false
        keyButton = NSButton(title: "选择／清除私钥", target: self, action: #selector(chooseKey))
        let buttons = NSStackView(views: [connectButton, disconnectButton, keyButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        let note = NSTextField(wrappingLabelWithString:
            "此原型仅验证 SSH / JumpServer 连接。密码、口令、验证码请在终端输入。暂不支持 rz/sz、拖拽上传、会话保存或快捷命令。⌘N 新建独立窗口。")
        note.textColor = .secondaryLabelColor
        let form = NSStackView(views: [grid, buttons, note])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 10
        form.translatesAutoresizingMaskIntoConstraints = false
        note.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        terminalContainer.translatesAutoresizingMaskIntoConstraints = false
        terminalContainer.wantsLayer = true
        terminalContainer.layer?.backgroundColor = NSColor.black.cgColor
        status.translatesAutoresizingMaskIntoConstraints = false
        status.lineBreakMode = .byTruncatingMiddle
        content.addSubview(form)
        content.addSubview(terminalContainer)
        content.addSubview(status)
        NSLayoutConstraint.activate([
            form.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            form.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            form.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            terminalContainer.topAnchor.constraint(equalTo: form.bottomAnchor, constant: 12),
            terminalContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            terminalContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            terminalContainer.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -8),
            terminalContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8)
        ])
    }

    @objc private func chooseKey() {
        if !identity.stringValue.isEmpty { identity.stringValue = ""; return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "选择 SSH 私钥文件；不会把文件内容写入项目或日志。"
        if panel.runModal() == .OK, let url = panel.url { identity.stringValue = url.path }
    }

    @objc private func connect() {
        guard !hasRunningSession else { return }
        do {
            let config = try SSHLaunchConfiguration(host: host.stringValue, port: port.stringValue,
                                                    username: username.stringValue, identityFile: identity.stringValue)
            if let path = config.identityFile {
                let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isRegularFileKey])
                guard values.isRegularFile == true, FileManager.default.isReadableFile(atPath: path) else {
                    throw ConfigurationError("选中的私钥不是可读取的普通文件。")
                }
            }
            let next = SSHSession(configuration: config)
            session = next
            terminalContainer.subviews.forEach { $0.removeFromSuperview() }
            next.terminal.frame = terminalContainer.bounds
            next.terminal.autoresizingMask = [.width, .height]
            terminalContainer.addSubview(next.terminal)
            next.terminal.unregisterDraggedTypes()
            next.onStatus = { [weak self, weak next] message in
                guard let self, self.session === next else { return }
                self.status.stringValue = "\(config.endpointLabel)  |  \(message)"
            }
            next.onFinished = { [weak self, weak next] in
                guard let self, self.session === next else { return }
                self.setFormEnabled(true)
                self.onSessionChanged?()
                if self.closeAfterExit { self.window?.performClose(nil) }
            }
            setFormEnabled(false)
            window?.title = "\(kind.titleOfSelectedItem ?? "SSH") · \(config.endpointLabel)"
            next.start()
            window?.makeFirstResponder(next.terminal)
            onSessionChanged?()
        } catch {
            let alert = NSAlert()
            alert.messageText = "暂时无法连接"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func setFormEnabled(_ enabled: Bool) {
        host.isEnabled = enabled; port.isEnabled = enabled; username.isEnabled = enabled
        kind.isEnabled = enabled; keyButton.isEnabled = enabled
        connectButton.isEnabled = enabled; disconnectButton.isEnabled = !enabled
    }

    @objc private func disconnect() {
        guard hasRunningSession else { return }
        let alert = NSAlert()
        alert.messageText = "断开这个窗口的连接？"
        alert.informativeText = "这不会断开其他窗口的连接。远端任务能否继续运行取决于服务器端的会话管理。"
        alert.addButton(withTitle: "断开")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn { stopSession() }
    }

    func stopSession() { disconnectButton.isEnabled = false; session?.disconnect() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasRunningSession else { return true }
        if closeAfterExit { return false }
        let alert = NSAlert()
        alert.messageText = "关闭窗口并断开连接？"
        alert.informativeText = "当前窗口还有 SSH 进程，关闭前将断开它。"
        alert.addButton(withTitle: "断开并关闭")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        closeAfterExit = true
        stopSession()
        return false // Wait for the child termination callback, retaining the session.
    }

    func windowWillClose(_ notification: Notification) { onClosed?() }
}
