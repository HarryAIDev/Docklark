import AppKit
import SessionCore

/// One fixed-height connection and resource strip. Secondary metrics stay in a
/// detail popover so narrow panes retain CPU, memory and their settings controls.
@MainActor
final class ResourceMonitorBar: NSView {
    let metrics = NSStackView()
    let connectionField = label("未连接", small: true)
    let connectionStateField = label("", small: true)
    let detailsButton = NSButton(title: "详情", target: nil, action: nil)
    private let detailsPopover = NSPopover()
    private let detailsField = NSTextField(wrappingLabelWithString: "")
    private var connectionStatus = "未连接"
    private var dimensions: String?
    private var connectionState = TerminalSessionState.idle
    let stateField = label("○", small: true)
    let cpuField = label("CPU —", small: true)
    let memoryField = label("内存 —", small: true)
    let swapField = label("Swap —", small: true)
    let loadField = label("负载 —", small: true)
    let uptimeField = label("运行 —", small: true)
    let sourceField = label("", small: true)
    let settingsButton = NSButton(title: "监控 · 5秒 ▾", target: nil, action: nil)
    let preferences: ResourceMonitorPreferences
    var onPreferencesChanged: (() -> Void)?
    var onRefresh: (() -> Void)?
    private var lastPresentation = ResourceMonitorPresentation()
    private var endpoint: String?

    init(preferences: ResourceMonitorPreferences = .shared) {
        self.preferences = preferences
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 6
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        settingsButton.bezelStyle = .rounded; settingsButton.controlSize = .small
        settingsButton.font = .systemFont(ofSize: 11)
        settingsButton.target = self; settingsButton.action = #selector(showSettings)
        settingsButton.setAccessibilityLabel("资源监控设置与刷新间隔")
        settingsButton.setContentHuggingPriority(.required, for: .horizontal)
        settingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        for field in [cpuField, memoryField, swapField, loadField, uptimeField] {
            field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        }
        detailsButton.bezelStyle = .rounded; detailsButton.controlSize = .small
        detailsButton.font = .systemFont(ofSize: 11)
        detailsButton.target = self; detailsButton.action = #selector(showDetails)
        detailsButton.setAccessibilityLabel("连接与资源详情")
        for button in [settingsButton, detailsButton] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        connectionField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        connectionField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        connectionField.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        for field in [stateField, cpuField, memoryField, connectionStateField] {
            field.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        metrics.orientation = .horizontal; metrics.alignment = .centerY; metrics.spacing = 8
        metrics.distribution = .fill; metrics.detachesHiddenViews = true
        for field in [stateField, connectionField, connectionStateField, cpuField, memoryField, spacer] { metrics.addArrangedSubview(field) }
        for child in [metrics, detailsButton, settingsButton] { child.translatesAutoresizingMaskIntoConstraints = false; addSubview(child) }
        NSLayoutConstraint.activate([
            metrics.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            metrics.topAnchor.constraint(equalTo: topAnchor), metrics.bottomAnchor.constraint(equalTo: bottomAnchor),
            metrics.trailingAnchor.constraint(equalTo: detailsButton.leadingAnchor, constant: -6),
            detailsButton.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -4),
            detailsButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            settingsButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            settingsButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        let controller = NSViewController(); controller.view = NSView()
        detailsField.font = .systemFont(ofSize: 12); detailsField.isSelectable = true
        pin(detailsField, to: controller.view, inset: 14)
        detailsField.widthAnchor.constraint(equalToConstant: 390).isActive = true
        detailsPopover.contentViewController = controller; detailsPopover.behavior = .transient
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged(_:)),
                                               name: ResourceMonitorPreferences.changed, object: nil)
        update(ResourceMonitorPresentation(), endpoint: nil); updateBackground()
    }
    required init?(coder: NSCoder) { fatalError("Use init(preferences:)") }
    override func layout() {
        let hideState = bounds.width < 680
        if connectionStateField.isHidden != hideState { connectionStateField.isHidden = hideState }
        super.layout()
    }
    func updateConnection(endpoint: String?, status: String, state: TerminalSessionState, dimensions: String?) {
        self.endpoint = endpoint; connectionStatus = status; self.dimensions = dimensions; connectionState = state
        connectionField.stringValue = endpoint ?? "未连接"
        connectionStateField.stringValue = state == .connected ? "已连接" : String(status.split(separator: "；").first ?? "").prefix(16).description
        stateField.stringValue = state.indicator
        stateField.textColor = state == .connected ? .systemGreen : (state == .connecting ? .systemOrange : .secondaryLabelColor)
        connectionField.toolTip = "\(endpoint ?? "未连接")\n\(status)" + (dimensions.map { "\n终端尺寸：\($0)" } ?? "")
        updateDetails()
    }
    private(set) var detailsText = ""
    private func updateDetails() {
        detailsText = "连接：\(endpoint ?? "未连接")\n状态：\(connectionStatus)" +
            (dimensions.map { "\n终端尺寸：\($0)" } ?? "") + "\n\n" +
            [cpuField.stringValue, memoryField.stringValue, swapField.stringValue, loadField.stringValue,
             uptimeField.stringValue, sourceField.stringValue, lastPresentation.message].joined(separator: "\n") +
            "\n\n指标来自 SSH 登录入口，不跟随终端内嵌套 ssh、sudo 或堡垒机菜单。" +
            (lastPresentation.isStale ? "\n资源数据已过期。" : "")
        detailsField.stringValue = detailsText
        detailsField.toolTip = [cpuField.toolTip, memoryField.toolTip, swapField.toolTip, loadField.toolTip, uptimeField.toolTip].compactMap { $0 }.joined(separator: "\n\n")
        detailsButton.toolTip = detailsText
        setAccessibilityLabel(detailsText)
        needsLayout = true
        if detailsPopover.isShown {
            detailsField.preferredMaxLayoutWidth = 390
            detailsPopover.contentSize = NSSize(width: 418, height: max(180, detailsField.intrinsicContentSize.height + 28))
        }
    }
    @objc private func showDetails() {
        if detailsPopover.isShown { detailsPopover.close(); return }
        detailsField.preferredMaxLayoutWidth = 390
        detailsPopover.contentSize = NSSize(width: 418, height: max(180, detailsField.intrinsicContentSize.height + 28))
        detailsPopover.show(relativeTo: detailsButton.bounds, of: detailsButton, preferredEdge: .maxY)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateBackground() }
    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.8).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        }
        layer?.borderWidth = 0.5
    }
    @objc private func preferencesChanged(_ note: Notification) {
        guard let source = note.object as? ResourceMonitorPreferences, source === preferences else { return }
        update(lastPresentation, endpoint: endpoint); onPreferencesChanged?()
    }
    func update(_ presentation: ResourceMonitorPresentation, endpoint: String?) {
        lastPresentation = presentation; self.endpoint = endpoint
        defer { updateDetails() }
        settingsButton.title = preferences.isEnabled ? "监控 · \(preferences.interval)秒 ▾" : "监控 · 已暂停 ▾"
        settingsButton.toolTip = "点击设置刷新间隔（1～3600 秒）、立即刷新或暂停；全部窗口共享并保存。"
        func percent(_ value: Double) -> String { String(format: "%.1f%%", value) }
        func bytes(_ kib: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(kib) * 1024, countStyle: .memory) }
        let timestamp = presentation.updatedAt.map { DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium) }
        let detail = "SSH 入口：\(endpoint ?? "未连接")\n\(presentation.message)\n" +
            (timestamp.map { "上次成功采集：\($0)\n" } ?? "") +
            "通过独立通道采集 SSH 登录入口；不会跟随堡垒机菜单或终端内嵌套 ssh。更多指标与连接状态可在详情中查看。"
        toolTip = detail; stateField.toolTip = detail; sourceField.toolTip = detail
        for field in [cpuField, memoryField, swapField, loadField, uptimeField, sourceField] {
            field.textColor = presentation.isStale ? .secondaryLabelColor : .labelColor
        }
        setAccessibilityLabel("资源监控，" + presentation.message + (presentation.isStale ? "，数据已过期" : ""))
        guard let sample = presentation.sample else {
            cpuField.stringValue = "CPU —"; memoryField.stringValue = "内存 —"; swapField.stringValue = "Swap —"
            loadField.stringValue = "负载 —"; uptimeField.stringValue = "运行 —"
            sourceField.stringValue = presentation.message
            // Long failures stay in the tooltip, without expanding the scroll area indefinitely.
            sourceField.stringValue = String(sourceField.stringValue.prefix(36))
            for field in [cpuField, memoryField, swapField, loadField, uptimeField] { field.toolTip = detail }
            return
        }
        let stale = presentation.isStale ? "*" : ""
        cpuField.stringValue = "CPU " + (presentation.cpuPercent.map(percent) ?? "—") + stale
        memoryField.stringValue = "内存 " + (sample.memoryIsEstimated ? "≈" : "") + percent(sample.memoryPercent) + stale
        swapField.stringValue = "Swap " + (sample.swapPercent.map(percent) ?? "未启用")
        loadField.stringValue = "负载 " + sample.load.map { String(format: "%.2f", $0) }.joined(separator: " / ")
        uptimeField.stringValue = "运行 \(sample.uptimeLabel)"
        sourceField.stringValue = "\(sample.platform.rawValue) · SSH入口 · \(sample.hostname)" + (timestamp.map { " · \($0)" } ?? "")
        cpuField.toolTip = "\(sample.cpuCount) 个逻辑 CPU 的整体使用率，范围 0～100%。" +
            (sample.platform == .macOS ? "macOS 使用 top 的第二次快照，覆盖约 1 秒的采样区间。" : "Linux 使用相邻两次计数差值，不重复计算 guest；首次采样需等待下一次刷新。") + "\n\(detail)"
        memoryField.toolTip = "已用 \(bytes(sample.memoryUsedKiB)) / 总计 \(bytes(sample.memoryTotalKiB))\n" +
            (sample.platform == .macOS ? "macOS 估算：(活跃页 + 固定页 + 压缩器占用页) × 实际页大小；不是活动监视器内存压力指标。" :
                (sample.memoryIsEstimated ? "旧内核没有 MemAvailable，使用可回收缓存近似估算。" : "按 MemTotal − MemAvailable 计算。")) + "\n\(detail)"
        swapField.toolTip = "已用 \(bytes(sample.swapUsedKiB)) / 总计 \(bytes(sample.swapTotalKiB))\n\(detail)"
        loadField.toolTip = "1 / 5 / 15 分钟负载平均值（不是百分比）；逻辑 CPU：\(sample.cpuCount)。\n\(detail)"
        uptimeField.toolTip = "目标内核运行时长，不是本次 SSH 连接时长。\n\(detail)"
        setAccessibilityLabel("资源监控，\(sample.hostname)，\(cpuField.stringValue)，\(memoryField.stringValue)，\(swapField.stringValue)，\(loadField.stringValue)，\(uptimeField.stringValue)" + (presentation.isStale ? "，数据已过期" : ""))
    }
    @objc private func showSettings() {
        let menu = NSMenu(); menu.autoenablesItems = false
        let heading = NSMenuItem(title: "刷新间隔 · 全局设置", action: nil, keyEquivalent: "")
        heading.isEnabled = false; menu.addItem(heading)
        for seconds in [1, 2, 5, 10, 30, 60] {
            let item = ActionMenuItem("\(seconds) 秒" + (seconds == 5 ? "（默认）" : "")) { [weak self] in
                _ = self?.preferences.setInterval(seconds)
            }
            item.state = preferences.interval == seconds ? .on : .off; menu.addItem(item)
        }
        menu.addItem(ActionMenuItem("自定义间隔…") { [weak self] in self?.customInterval() })
        menu.addItem(.separator())
        let refresh = ActionMenuItem("立即刷新") { [weak self] in self?.onRefresh?() }
        refresh.isEnabled = preferences.isEnabled; menu.addItem(refresh)
        menu.addItem(ActionMenuItem(preferences.isEnabled ? "暂停监控" : "恢复监控") { [weak self] in
            guard let self else { return }; self.preferences.setEnabled(!self.preferences.isEnabled)
        })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: settingsButton.bounds.height), in: settingsButton)
    }
    private func customInterval() {
        let input = NSTextField(string: String(preferences.interval)); input.frame.size = NSSize(width: 220, height: 26)
        let alert = NSAlert(); alert.messageText = "监控刷新间隔"
        alert.informativeText = "请输入 1～3600 秒的整数，默认 5 秒。设置保存到本机并用于全部窗口；慢请求不会叠加。"
        alert.accessoryView = input; alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = input
        while alert.runModal() == .alertFirstButtonReturn {
            let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
               let seconds = Int(text), preferences.setInterval(seconds) { return }
            message("刷新间隔无效", "请输入 1～3600 秒之间的整数。")
        }
    }
}
