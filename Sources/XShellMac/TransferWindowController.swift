import AppKit
import SessionCore

@MainActor
final class TransferWindowController: NSWindowController, NSWindowDelegate {
    // Keep a terminal result visible even if its originating tab has since been closed.
    private static var visibleControllers: [UUID: TransferWindowController] = [:]
    private let id = UUID()
    private let defaults: UserDefaults
    private var closeTask: Task<Void, Never>?
    private var lastBatch: UUID?
    private(set) var snapshot = TransferPresentation()
    var onCancel: (() -> Bool)?
    var onAutoClosed: (() -> Void)?
    private let filename = label("—")
    private let total = label("—")
    private let bytes = label("—")
    private let speed = label("—")
    private let status = NSTextField(wrappingLabelWithString: "准备传输")
    private let heading = label("ZMODEM 文件传输")
    let progress = NSProgressIndicator()
    let percentage = label("—")
    private let byteHeading = label("已传大小：")
    private var animatingProgress = false
    let autoClose = NSButton(checkboxWithTitle: "传输完成后关闭此窗口", target: nil, action: nil)
    private(set) var folderButton: NSButton!
    private(set) var cancelButton: NSButton!
    private let sessionName: () -> String

    init(sessionName: @escaping () -> String, defaults: UserDefaults = .standard) {
        self.sessionName = sessionName; self.defaults = defaults
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 390),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false; window.delegate = self; window.tabbingMode = .disallowed
        window.title = "文件传输 · \(sessionName())"
        autoClose.state = (defaults.object(forKey: "Docklark.Transfer.AutoClose") as? Bool ?? true) ? .on : .off
        autoClose.target = self; autoClose.action = #selector(autoCloseChanged)
        buildInterface(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(sessionName:)") }
    private func buildInterface() {
        guard let root = window?.contentView else { return }
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 42).isActive = true; icon.heightAnchor.constraint(equalToConstant: 42).isActive = true
        let header = NSStackView(views: [icon, heading]); header.spacing = 14
        progress.style = .bar; progress.minValue = 0; progress.maxValue = 1; progress.isIndeterminate = false
        progress.isDisplayedWhenStopped = true
        percentage.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        percentage.alignment = .right
        percentage.widthAnchor.constraint(equalToConstant: 56).isActive = true
        let progressRow = NSStackView(views: [progress, percentage]); progressRow.spacing = 12
        progress.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let grid = NSGridView(views: [[label("文件名："), filename], [label("文件大小："), total],
                                     [byteHeading, bytes], [label("传输速率："), speed]])
        grid.rowSpacing = 10; grid.columnSpacing = 18
        for index in 0..<4 { grid.row(at: index).height = 20 }
        grid.setContentHuggingPriority(.required, for: .vertical)
        grid.column(at: 0).width = 90
        filename.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filename.lineBreakMode = .byTruncatingMiddle
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        status.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        status.heightAnchor.constraint(greaterThanOrEqualToConstant: 58).isActive = true
        folderButton = ActionButton("打开文件夹") { [weak self] in
            if let directory = self?.snapshot.localDirectory { NSWorkspace.shared.open(directory) }
        }
        cancelButton = ActionButton("取消传输") { [weak self] in self?.window?.performClose(nil) }
        let buttons = NSStackView(views: [folderButton, cancelButton]); buttons.spacing = 12
        let stack = NSStackView(views: [header, progressRow, grid, status, autoClose, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12; stack.distribution = .fill
        pin(stack, to: root, inset: 20)
        for view in [progressRow, grid, status] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        folderButton.isEnabled = false
    }
    func update(_ state: TransferPresentation, ownerWindow: NSWindow? = nil) {
        snapshot = state
        closeTask?.cancel(); closeTask = nil
        if lastBatch != state.batchID {
            lastBatch = state.batchID
            if let ownerWindow, let window {
                let frame = ownerWindow.frame
                window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
            }
            showWindow(nil); window?.makeKeyAndOrderFront(nil)
            Self.visibleControllers[id] = self
        }
        let direction = state.upload ? "发送" : "接收"
        window?.title = "文件传输：ZMODEM \(direction) · \(sessionName())"
        heading.stringValue = "ZMODEM \(direction)文件"
        filename.stringValue = state.filename.isEmpty ? "等待文件信息…" : state.filename
        filename.toolTip = state.filename
        total.stringValue = state.total.map(Self.byteText) ?? "—"
        bytes.stringValue = Self.byteText(state.bytes)
        speed.stringValue = state.bytesPerSecond > 0 ? "\(Self.byteText(Int64(min(state.bytesPerSecond, Double(Int64.max / 2))))) / 秒" : "—"
        // Stop while still indeterminate, then change mode. Do not repeatedly
        // restart an AppKit animation on every byte update or reuse it for a known total.
        let shouldAnimate = state.isActive && state.total == nil
        if animatingProgress && !shouldAnimate { progress.stopAnimation(nil); animatingProgress = false }
        progress.isIndeterminate = shouldAnimate
        if shouldAnimate && !animatingProgress { progress.startAnimation(nil); animatingProgress = true }
        progress.doubleValue = state.fraction
        percentage.stringValue = state.total != nil || state.phase == .completed ? String(format: "%.1f%%", state.fraction * 100) : "—"
        byteHeading.stringValue = state.upload ? "远端已确认：" : "已接收大小："
        status.stringValue = state.statusText
        status.toolTip = status.stringValue
        folderButton.isEnabled = state.localDirectory != nil
        cancelButton.title = state.isActive ? "取消传输" : "关闭"
        if state.phase != .idle, !state.isActive, !state.mayAutoClose, window?.isVisible != true {
            showWindow(nil); window?.orderFront(nil); Self.visibleControllers[id] = self
        }
        scheduleAutoClose()
    }
    private static func byteText(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    @objc private func autoCloseChanged() {
        defaults.set(autoClose.state == .on, forKey: "Docklark.Transfer.AutoClose")
        closeTask?.cancel(); scheduleAutoClose()
    }
    private func scheduleAutoClose() {
        guard snapshot.mayAutoClose, autoClose.state == .on else { return }
        let batch = snapshot.batchID
        // completionNotice is delivered synchronously after completed by the engine.
        // Defer closing until that event has had a chance to suppress automatic dismissal.
        closeTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, self.snapshot.batchID == batch,
                  self.snapshot.mayAutoClose, self.autoClose.state == .on else { return }
            self.window?.close(); self.onAutoClosed?()
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard snapshot.isActive else { return true }
        return onCancel?() ?? false
    }
    func windowWillClose(_ notification: Notification) {
        closeTask?.cancel(); closeTask = nil; Self.visibleControllers.removeValue(forKey: id)
    }
}
