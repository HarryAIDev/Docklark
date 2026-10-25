import AppKit
import SessionCore

/// A fixed-height strip that sheds lower-priority fields using measured text widths.
@MainActor
final class ResourceMonitorBar: NSView {
    let metrics = NSStackView()
    let connectionField = label(L10n.text("common.not_connected"), small: true)
    let connectionStateField = label("", small: true)
    let terminalInfoField = label("", small: true)
    private var sessionStatus = SessionStatusPresentation()
    let detailsButton = WorkspaceHoverButton(title: L10n.text("resource_monitor_bar.details"), target: nil, action: nil)
    let transcriptButton = ActionButton(toolText("日志", "Log")) {}
    func updateTranscript(active: Bool, paused: Bool, visible: Bool, action: @escaping () -> Void) {
        transcriptButton.isHidden = !visible
        transcriptButton.title = active ? (paused ? toolText("Ⅱ 记录暂停", "Ⅱ Paused") : toolText("● 正在记录", "● Recording")) : toolText("日志", "Log")
        transcriptButton.handler = action
    }
    let detailsPopover = NSPopover()
    let detailsField = NSTextField(wrappingLabelWithString: "")
    private var connectionStatus = L10n.text("common.not_connected")
    private var dimensions: String?
    private var connectionState = TerminalSessionState.idle
    let stateField = label("○", small: true)
    let cpuField = label("CPU —", small: true)
    let memoryField = label(L10n.text("resource_monitor_bar.memory"), small: true)
    let networkField = label("↓ — / ↑ —", small: true)
    let swapField = label("Swap —", small: true)
    let loadField = label(L10n.text("resource_monitor_bar.load"), small: true)
    let uptimeField = label(L10n.text("resource_monitor_bar.uptime"), small: true)
    let sourceField = label("", small: true)
    let settingsButton = WorkspaceHoverButton(title: L10n.text("resource_monitor_bar.monitor_5s"), target: nil, action: nil)
    let preferences: ResourceMonitorPreferences
    var onPreferencesChanged: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onContentWidthChanged: (() -> Void)?
    var scrollsAllMetrics = false
    var scrollingContentWidth: CGFloat {
        let fields = [stateField, connectionStateField, cpuField, memoryField, networkField, swapField, loadField, uptimeField] +
            (terminalInfoField.stringValue.isEmpty ? [] : [terminalInfoField])
        return ceil(38 + min(320, max(56, connectionField.intrinsicContentSize.width)) +
            fields.reduce(0) { $0 + $1.intrinsicContentSize.width } + CGFloat(fields.count + 2) * 8 +
            detailsButton.intrinsicContentSize.width + settingsButton.intrinsicContentSize.width)
    }
    private var lastPresentation = ResourceMonitorPresentation()
    private var endpoint: String?
    private var connectionMinimum: NSLayoutConstraint!
    private var connectionMaximum: NSLayoutConstraint!

    init(preferences: ResourceMonitorPreferences = .shared) {
        self.preferences = preferences
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 6
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        settingsButton.bezelStyle = .rounded; settingsButton.controlSize = .small
        settingsButton.font = .systemFont(ofSize: 11)
        settingsButton.target = self; settingsButton.action = #selector(showSettings)
        settingsButton.setAccessibilityLabel(L10n.text("resource_monitor_bar.resource_monitoring_settings_and_refresh_interval"))
        settingsButton.setContentHuggingPriority(.required, for: .horizontal)
        settingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        for field in [cpuField, memoryField, networkField, swapField, loadField, uptimeField, terminalInfoField] {
            field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        }
        detailsButton.bezelStyle = .rounded; detailsButton.controlSize = .small
        detailsButton.font = .systemFont(ofSize: 11)
        detailsButton.target = self; detailsButton.action = #selector(showDetails)
        detailsButton.setAccessibilityLabel(L10n.text("resource_monitor_bar.connection_and_resource_details"))
        for button in [settingsButton, detailsButton] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        transcriptButton.hoverFeedback.enabled = true; transcriptButton.controlSize = .small; transcriptButton.font = .systemFont(ofSize: 11)
        transcriptButton.isHidden = true; transcriptButton.identifier = .init("Docklark.Transcript.Status")
        transcriptButton.setAccessibilityLabel(toolText("会话日志记录状态与操作", "Transcript status and controls"))
        connectionField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        connectionField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        connectionMaximum = connectionField.widthAnchor.constraint(lessThanOrEqualToConstant: 320)
        connectionMaximum.isActive = true
        connectionMinimum = connectionField.widthAnchor.constraint(greaterThanOrEqualToConstant: 32)
        connectionMinimum.isActive = true
        stateField.setContentCompressionResistancePriority(.required, for: .horizontal)
        // Optional metrics must not become the window's hard minimum width before
        // layout has a chance to hide them for the newly allocated viewport.
        for field in [cpuField, memoryField, networkField, swapField, loadField, uptimeField, connectionStateField, terminalInfoField] {
            field.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        metrics.orientation = .horizontal; metrics.alignment = .centerY; metrics.spacing = 8
        metrics.setClippingResistancePriority(.defaultLow, for: .horizontal)
        metrics.distribution = .fill; metrics.detachesHiddenViews = true
        terminalInfoField.isHidden = true
        for field in [stateField, connectionField, connectionStateField, terminalInfoField, cpuField, memoryField, networkField, swapField, loadField, uptimeField, transcriptButton, spacer] { metrics.addArrangedSubview(field) }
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
        updateSettingsTitle()
        updateVisibleMetrics()
        super.layout()
    }
    private func updateVisibleMetrics() {
        guard bounds.width > 0 else { return }
        if connectionState == .idle || connectionState == .disconnected || connectionState == .closed {
            for field in [connectionStateField, cpuField, memoryField, networkField, swapField, loadField, uptimeField, terminalInfoField] { field.isHidden = true }
            settingsButton.isHidden = true; detailsButton.isHidden = true; return
        }
        settingsButton.isHidden = false; detailsButton.isHidden = false
        terminalInfoField.isHidden = terminalInfoField.stringValue.isEmpty
        let optional = [uptimeField, loadField, swapField] + (terminalInfoField.stringValue.isEmpty ? [] : [terminalInfoField]) + [connectionStateField, networkField, memoryField, cpuField]
        if scrollsAllMetrics {
            metrics.spacing = 8
            connectionMinimum.constant = min(320, max(56, connectionField.intrinsicContentSize.width))
            connectionMaximum.constant = 320
            for field in optional { field.isHidden = false }
            return
        }
        let spacing: CGFloat = bounds.width < 420 ? 4 : 8
        metrics.spacing = spacing
        let minimum: CGFloat = bounds.width < 420 ? 32 : 56
        connectionMinimum.constant = minimum
        let available = max(0, bounds.width - 24 - detailsButton.intrinsicContentSize.width - settingsButton.intrinsicContentSize.width)
        var visible = optional
        func needed() -> CGFloat {
            stateField.intrinsicContentSize.width + minimum + visible.reduce(0) { $0 + $1.intrinsicContentSize.width } + spacing * CGFloat(visible.count + 2)
        }
        while needed() > available, !visible.isEmpty { visible.removeFirst() }
        connectionMaximum.constant = max(minimum, min(320, available - (needed() - minimum)))
        for field in optional {
            let hidden = !visible.contains { $0 === field }
            if field.isHidden != hidden { field.isHidden = hidden }
        }
    }
    private func updateSettingsTitle() {
        let compact = bounds.width > 0 && bounds.width < 420
        let title: String
        if compact {
            title = preferences.isEnabled ? L10n.text("monitor.compact_interval", "\(preferences.interval)") : L10n.text("monitor.compact_paused")
        } else {
            title = preferences.isEnabled ? L10n.text("resource_monitor_bar.monitor_s", "\(preferences.interval)") : L10n.text("resource_monitor_bar.monitor_paused")
        }
        if settingsButton.title != title { settingsButton.title = title }
    }
    func updateConnection(endpoint: String?, status: String, state: TerminalSessionState, dimensions: String?) {
        defer { onContentWidthChanged?() }
        self.endpoint = endpoint; connectionStatus = status; self.dimensions = dimensions; connectionState = state
        connectionField.stringValue = endpoint ?? L10n.text("common.not_connected")
        connectionStateField.stringValue = state == .connected ? L10n.text("resource_monitor_bar.connected") : String(status.split(separator: "；").first ?? "").prefix(16).description
        stateField.stringValue = state.indicator
        stateField.textColor = state == .connected ? .systemGreen : (state == .connecting ? .systemOrange : .secondaryLabelColor)
        connectionField.toolTip = "\(endpoint ?? L10n.text("common.not_connected"))\n\(status)" + (dimensions.map { L10n.text("resource_monitor_bar.nterminal_size", "\($0)") } ?? "")
        updateDetails()
        needsLayout = true
    }
    func updateSessionStatus(_ value: SessionStatusPresentation) {
        guard value != sessionStatus else { return }
        sessionStatus = value
        let transport: String? = switch value.transport {
        case .ssh2: "SSH2"
        case .local: L10n.text("activity.local")
        case nil: nil
        }
        terminalInfoField.stringValue = [transport, value.terminalType, value.dimensions].compactMap { $0 }.joined(separator: " · ")
        terminalInfoField.toolTip = terminalInfoField.stringValue
        terminalInfoField.isHidden = terminalInfoField.stringValue.isEmpty
        onContentWidthChanged?(); updateDetails()
    }
    private(set) var detailsText = ""
    private func updateDetails() {
        func capacity(_ label: String, used: UInt64, total: UInt64) -> String {
            let usedText = ByteCountFormatter.string(fromByteCount: Int64(used) * 1024, countStyle: .memory)
            let totalText = ByteCountFormatter.string(fromByteCount: Int64(total) * 1024, countStyle: .memory)
            return L10n.text("resource_monitor_bar.metric_capacity", label, usedText, totalText)
        }
        let memory = lastPresentation.sample.map {
            capacity(memoryField.stringValue, used: $0.memoryUsedKiB, total: $0.memoryTotalKiB)
        } ?? memoryField.stringValue
        let swap = lastPresentation.sample.map {
            $0.swapTotalKiB == 0 ? swapField.stringValue :
                capacity(swapField.stringValue, used: $0.swapUsedKiB, total: $0.swapTotalKiB)
        } ?? swapField.stringValue
        detailsText = L10n.text("resource_monitor_bar.connection_nstatus", "\(endpoint ?? L10n.text("common.not_connected"))", "\(connectionStatus)") +
            (dimensions.map { L10n.text("resource_monitor_bar.nterminal_size", "\($0)") } ?? "") + "\n\n" +
            [terminalInfoField.stringValue, cpuField.stringValue, memory, swap, loadField.stringValue,
             uptimeField.stringValue, networkField.stringValue, sourceField.stringValue, lastPresentation.message].filter { !$0.isEmpty }.joined(separator: "\n") +
            (lastPresentation.isStale ? L10n.text("resource_monitor_bar.nresource_data_is_stale") : "")
        detailsField.stringValue = detailsText
        detailsField.toolTip = nil
        detailsButton.toolTip = L10n.text("resource_monitor_bar.connection_and_resource_details")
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
        defer { onContentWidthChanged?() }
        lastPresentation = presentation; self.endpoint = endpoint
        defer { updateDetails() }
        updateSettingsTitle()
        settingsButton.toolTip = L10n.text("resource_monitor_bar.set_the_refresh_interval_1_3600_seconds_refresh_now")
        func percent(_ value: Double) -> String { String(format: "%.1f%%", value) }
        func bytes(_ kib: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(kib) * 1024, countStyle: .memory) }
        let timestamp = presentation.updatedAt.map { DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium) }
        let detail = L10n.text("resource_monitor_bar.ssh_endpoint_n_n", "\(endpoint ?? L10n.text("common.not_connected"))", "\(presentation.message)") +
            (timestamp.map { L10n.text("resource_monitor_bar.last_successful_update_n", "\($0)") } ?? "") +
            L10n.text("resource_monitor_bar.collected_from_the_ssh_login_endpoint_through_a_dedicated")
        toolTip = detail; stateField.toolTip = detail; sourceField.toolTip = detail
        for field in [cpuField, memoryField, networkField, swapField, loadField, uptimeField, sourceField] {
            field.textColor = presentation.isStale ? .secondaryLabelColor : .labelColor
        }
        setAccessibilityLabel(L10n.text("resource_monitor_bar.resource_monitor") + presentation.message + (presentation.isStale ? L10n.text("resource_monitor_bar.data_stale") : ""))
        guard let sample = presentation.sample else {
            networkField.stringValue = "↓ — / ↑ —"
            cpuField.stringValue = "CPU —"; memoryField.stringValue = L10n.text("resource_monitor_bar.memory"); swapField.stringValue = "Swap —"
            loadField.stringValue = L10n.text("resource_monitor_bar.load"); uptimeField.stringValue = L10n.text("resource_monitor_bar.uptime")
            sourceField.stringValue = presentation.message
            // Long failures stay in the tooltip, without expanding the scroll area indefinitely.
            sourceField.stringValue = String(sourceField.stringValue.prefix(36))
            for field in [cpuField, memoryField, networkField, swapField, loadField, uptimeField] { field.toolTip = detail }
            return
        }
        let selectedInterface = UserDefaults.standard.string(forKey: "Docklark.NetworkInterface." + (endpoint ?? "")) ?? sample.defaultInterface
        let network = selectedInterface.flatMap { presentation.networkRates[$0] }
        networkField.stringValue = "NET ↓ " + MetricFormat.rate(network?.received) + " ↑ " + MetricFormat.rate(network?.sent) + (presentation.isStale ? "*" : "")
        networkField.toolTip = "SSH 主机网卡速率 / Host interface rate · " + (selectedInterface ?? "请选择网卡 / Choose an interface")
        let stale = presentation.isStale ? "*" : ""
        cpuField.stringValue = "CPU " + (presentation.cpuPercent.map(percent) ?? "—") + stale
        memoryField.stringValue = L10n.text("resource_monitor_bar.memory_2") + (sample.memoryIsEstimated ? "≈" : "") + percent(sample.memoryPercent) + stale
        swapField.stringValue = "Swap " + (sample.swapPercent.map(percent) ?? L10n.text("resource_monitor_bar.disabled"))
        loadField.stringValue = L10n.text("resource_monitor_bar.load_2") + sample.load.map { String(format: "%.2f", $0) }.joined(separator: " / ")
        uptimeField.stringValue = L10n.text("resource_monitor_bar.uptime_2", "\(sample.uptimeLabel)")
        sourceField.stringValue = L10n.text("resource_monitor_bar.ssh_endpoint", "\(sample.platform.rawValue)", "\(sample.hostname)") + (timestamp.map { " · \($0)" } ?? "")
        cpuField.toolTip = L10n.plural("resource_monitor_bar.overall_usage_across_logical_cpus_from_0_to_100", count: sample.cpuCount) +
            (sample.platform == .macOS ? L10n.text("resource_monitor_bar.macos_uses_the_second_top_snapshot_covering_approximately_one") : L10n.text("resource_monitor_bar.linux_uses_differences_between_consecutive_counters_without_double_counting")) + "\n\(detail)"
        memoryField.toolTip = L10n.text("resource_monitor_bar.used_total_n", "\(bytes(sample.memoryUsedKiB))", "\(bytes(sample.memoryTotalKiB))") +
            (sample.platform == .macOS ? L10n.text("resource_monitor_bar.macos_estimate_active_wired_compressor_pages_actual_page_size") :
                (sample.memoryIsEstimated ? L10n.text("resource_monitor_bar.this_older_kernel_has_no_memavailable_value_reclaimable_cache") : L10n.text("resource_monitor_bar.calculated_as_memtotal_memavailable"))) + "\n\(detail)"
        swapField.toolTip = L10n.text("resource_monitor_bar.used_total_n_2", "\(bytes(sample.swapUsedKiB))", "\(bytes(sample.swapTotalKiB))", "\(detail)")
        loadField.toolTip = L10n.text("resource_monitor_bar.1_5_15_minute_load_averages_not_percentages_logical", "\(sample.cpuCount)", "\(detail)")
        uptimeField.toolTip = L10n.text("resource_monitor_bar.target_kernel_uptime_not_the_duration_of_this_ssh", "\(detail)")
        setAccessibilityLabel(L10n.text("resource_monitor_bar.resource_monitor_2", "\(sample.hostname)", "\(cpuField.stringValue)", "\(memoryField.stringValue)", "\(swapField.stringValue)", "\(loadField.stringValue)", "\(uptimeField.stringValue)") + (presentation.isStale ? L10n.text("resource_monitor_bar.data_stale") : ""))
    }
    @objc private func showSettings() {
        let menu = NSMenu(); menu.autoenablesItems = false
        let heading = NSMenuItem(title: L10n.text("common.refresh_interval_global_setting"), action: nil, keyEquivalent: "")
        heading.isEnabled = false; menu.addItem(heading)
        for seconds in [1, 2, 5, 10, 30, 60] {
            let item = ActionMenuItem(L10n.plural("resource_monitor_bar.seconds", count: seconds) + (seconds == 5 ? L10n.text("common.default") : "")) { [weak self] in
                _ = self?.preferences.setInterval(seconds)
            }
            item.state = preferences.interval == seconds ? .on : .off; menu.addItem(item)
        }
        menu.addItem(ActionMenuItem(L10n.text("common.custom_interval")) { [weak self] in self?.customInterval() })
        menu.addItem(.separator())
        let refresh = ActionMenuItem(L10n.text("resource_monitor_bar.refresh_now")) { [weak self] in self?.onRefresh?() }
        refresh.isEnabled = preferences.isEnabled; menu.addItem(refresh)
        menu.addItem(ActionMenuItem(preferences.isEnabled ? L10n.text("resource_monitor_bar.pause_monitoring") : L10n.text("resource_monitor_bar.resume_monitoring")) { [weak self] in
            guard let self else { return }; self.preferences.setEnabled(!self.preferences.isEnabled)
        })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: settingsButton.bounds.height), in: settingsButton)
    }
    private func customInterval() {
        let input = NSTextField(string: String(preferences.interval)); input.frame.size = NSSize(width: 220, height: 26)
        let alert = NSAlert(); alert.messageText = L10n.text("common.monitoring_refresh_interval")
        alert.informativeText = L10n.text("resource_monitor_bar.enter_a_whole_number_from_1_to_3600_seconds")
        alert.accessoryView = input; alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = input
        while alert.runModal() == .alertFirstButtonReturn {
            let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
               let seconds = Int(text), preferences.setInterval(seconds) { return }
            message(L10n.text("common.invalid_refresh_interval"), L10n.text("resource_monitor_bar.enter_a_whole_number_from_1_to_3600_seconds_2"))
        }
    }
}
