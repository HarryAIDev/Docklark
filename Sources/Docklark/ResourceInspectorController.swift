import AppKit
import SessionCore

func toolText(_ chinese: String, _ english: String) -> String { L10n.language == .english ? english : chinese }

/// Tool panels paint their own semantic surface when embedded in a transparent workspace.
@MainActor
final class ToolPanelSurface: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.controlBackgroundColor.setFill()
            dirtyRect.fill()
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
final class ToolDocumentView: NSView { override var isFlipped: Bool { true } }

@MainActor
final class ToolDocumentStack: NSStackView { override var isFlipped: Bool { true } }

@MainActor
final class ResourceInspectorController: NSViewController {
    var sessionProvider: () -> SSHSession?
    var onAnalyze: ((String) -> Void)?
    private let cpuDetails = NSTextField(wrappingLabelWithString: "—")
    private let memoryDetails = NSTextField(wrappingLabelWithString: "—")
    private let ioDetails = NSTextField(wrappingLabelWithString: "—")
    private let coreUsage = CoreUsageView()
    private let loadTrend = LoadTrendView()
    private let cpuValue = NSTextField(labelWithString: "—")
    private let systemLabel = NSTextField(labelWithString: "")
    private let memoryOverview = MemoryOverviewView(frame: .zero)
    private let networkOverview = NetworkOverviewView(frame: .zero)
    private let processOverview = ProcessOverviewView(frame: .zero)
    var onOpenProcesses: (() -> Void)?
    private let host = NSTextField(wrappingLabelWithString: "")
    private let state = NSTextField(wrappingLabelWithString: "")
    private let metrics = NSTextField(wrappingLabelWithString: "")
    private let network = NSTextField(wrappingLabelWithString: "")
    private let details = NSTextField(wrappingLabelWithString: "")
    private let diskStatus = NSTextField(wrappingLabelWithString: "")
    private let disks = NSStackView()
    private var displayedDisks: [FilesystemUsage] = []
    private let interface = NSPopUpButton()
    private let duration = NSSegmentedControl(labels: ["1m", "5m", "15m"], trackingMode: .selectOne, target: nil, action: nil)
    private let cpuTrend = MetricTrendView(frame: .zero)
    private let netTrend = MetricTrendView(frame: .zero)
    private let allMounts = NSButton(checkboxWithTitle: toolText("显示全部挂载点", "Show all mounts"), target: nil, action: nil)
    private let historyToggle = NSButton(checkboxWithTitle: toolText("历史曲线", "History charts"), target: nil, action: nil)
    private let detailsToggle = NSButton(checkboxWithTitle: toolText("详细指标与统计口径", "Details & metric definitions"), target: nil, action: nil)
    private let processToggle = NSButton(checkboxWithTitle: toolText("Top 5 进程", "Top 5 processes"), target: nil, action: nil)
    private let processSort = NSSegmentedControl(labels: ["CPU", toolText("内存", "Memory")], trackingMode: .selectOne, target: nil, action: nil)
    private let processRows = NSTextField(wrappingLabelWithString: "")
    private let processStatus = NSTextField(wrappingLabelWithString: "")
    private let historySection = NSStackView()
    private let processSection = NSStackView()
    private let settings = ResourceMonitorBar()
    private let processConsumer = UUID()
    private var visibilityTimer: Timer?
    private let processes: ProcessSnapshotService
    private let monitoring: SessionMonitoringService

    init(sessionProvider: @escaping () -> SSHSession?, processes: ProcessSnapshotService = .shared, monitoring: SessionMonitoringService = .shared) {
        self.sessionProvider = sessionProvider; self.processes = processes; self.monitoring = monitoring
        super.init(nibName: nil, bundle: nil)
        view = ToolPanelSurface(frame: NSRect(x: 0, y: 0, width: 280, height: 650))
        view.identifier = .init("Docklark.Resources")
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        let document = ToolDocumentView(); scroll.documentView = document; pin(scroll, to: view)
        let stack = ToolDocumentStack(); stack.orientation = .vertical; stack.alignment = .leading
        stack.spacing = 8; stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(stack)
        document.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -10),
        ])
        host.font = .systemFont(ofSize: 12, weight: .semibold); host.maximumNumberOfLines = 3
        systemLabel.font = .systemFont(ofSize: 10, weight: .medium); systemLabel.textColor = .systemPurple; systemLabel.lineBreakMode = .byTruncatingMiddle
        cpuValue.font = .monospacedDigitSystemFont(ofSize: 30, weight: .bold)
        host.lineBreakMode = .byTruncatingMiddle
        for field in [host, state, metrics, network, details, diskStatus, processRows, processStatus] {
            field.isSelectable = true
            if field !== host { field.font = .systemFont(ofSize: 12) }
        }
        state.identifier = .init("Docklark.Resources.State")
        metrics.identifier = .init("Docklark.Resources.Summary")
        diskStatus.font = .systemFont(ofSize: 11); processStatus.font = .systemFont(ofSize: 11)
        duration.selectedSegment = 1; duration.target = self; duration.action = #selector(update)
        interface.target = self; interface.action = #selector(selectInterface)
        interface.setAccessibilityLabel(toolText("监控网卡", "Monitored interface"))
        for toggle in [allMounts, historyToggle, detailsToggle, processToggle] {
            toggle.target = self; toggle.action = #selector(togglesChanged)
            toggle.font = .systemFont(ofSize: 12)
        }
        processToggle.identifier = .init("Docklark.Resources.Processes")
        historyToggle.identifier = .init("Docklark.Resources.History")
        detailsToggle.identifier = .init("Docklark.Resources.Details")
        netTrend.network = true; cpuTrend.preferredHeight = 136; netTrend.preferredHeight = 136
        for section in [historySection, processSection, disks] {
            section.orientation = .vertical; section.alignment = .leading; section.spacing = 5
            section.detachesHiddenViews = true
        }
        for child in [duration, cpuTrend, netTrend] as [NSView] {
            historySection.addArrangedSubview(child)
            child.widthAnchor.constraint(equalTo: historySection.widthAnchor).isActive = true
        }
        processSort.selectedSegment = 0; processSort.target = self; processSort.action = #selector(updateProcesses)
        let open = ToolActionButton(toolText("完整进程列表…", "All processes…")) { [weak self] in self?.openDetails(.processes) }
        open.identifier = .init("Docklark.Resources.AllProcesses")
        for child in [processSort, processOverview, processStatus, open] as [NSView] {
            processSection.addArrangedSubview(child)
            child.widthAnchor.constraint(equalTo: processSection.widthAnchor).isActive = true
        }
        let analyze = ActionButton("让 AI 分析这份快照") { [weak self] in
            guard let self, let session = sessionProvider() else { return }
            onAnalyze?(monitoring.presentation(for: session).aiSnapshot(endpoint: session.monitoringEndpointLabel))
        }
        analyze.identifier = .init("Docklark.Resources.Analyze")
        analyze.controlSize = .small; analyze.isBordered = false
        processToggle.title = "实时更新"; processToggle.state = .on; processSection.isHidden = false
        for field in [cpuDetails, memoryDetails, ioDetails] { field.isSelectable = true; field.font = .systemFont(ofSize: 12) }
        let cards: [NSView] = [
            ResourceMetricCard("主机", symbol: "server.rack", views: [host, systemLabel, state, analyze], accent: .systemPurple),
            ResourceMetricCard("CPU 利用率", symbol: "cpu", views: [cpuValue, cpuDetails, coreUsage], accent: .systemCyan, open: { [weak self] in self?.openDetails(.cpu) }),
            ResourceMetricCard("CPU 负载", symbol: "waveform.path.ecg", views: [loadTrend], accent: .systemYellow, open: { [weak self] in self?.openDetails(.cpu) }),
            ResourceMetricCard("进程", symbol: "slider.horizontal.3", views: [processToggle, processSection], accent: .systemPink, open: { [weak self] in self?.openDetails(.processes) }),
            ResourceMetricCard("内存利用", symbol: "memorychip", views: [memoryOverview], accent: .systemPink, open: { [weak self] in self?.openDetails(.memory) }),
            ResourceMetricCard("网络使用情况", symbol: "network", views: [interface, networkOverview], accent: .systemOrange, open: { [weak self] in self?.openDetails(.network) }),
            ResourceMetricCard("IP 位置", symbol: "globe", views: [NSTextField(wrappingLabelWithString: "点击查看公网出口、城市与网络信息")], accent: .systemTeal, open: { [weak self] in self?.openDetails(.ip) }),
            ResourceMetricCard("存储", symbol: "internaldrive", views: [disks, diskStatus], accent: .systemGreen, open: { [weak self] in self?.openDetails(.storage) }),
            ResourceMetricCard("历史与统计口径", symbol: "chart.xyaxis.line", views: [historyToggle, historySection, detailsToggle, details]), settings]
        for item in cards { stack.addArrangedSubview(item); item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        historySection.isHidden = true; details.isHidden = true
        settings.onRefresh = { [weak self] in
            if let self, let s = self.sessionProvider() { self.monitoring.monitor(for: s).refreshNow() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(monitorChanged(_:)), name: SessionMonitoringService.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(processesChanged(_:)), name: ProcessSnapshotService.changed, object: processes)
    }
    required init?(coder: NSCoder) { fatalError("Use init(sessionProvider:)") }
    private func openDetails(_ section: ResourceDetailSection) {
        guard let session = sessionProvider() else { return }
        ResourceDetailCoordinator.shared.open(section, session: session)
    }
    isolated deinit {
        visibilityTimer?.invalidate(); processes.release(processConsumer)
        NotificationCenter.default.removeObserver(self)
    }
    override func viewDidAppear() {
        super.viewDidAppear(); update()
        visibilityTimer?.invalidate()
        visibilityTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateProcesses() }
        }
    }
    override func viewWillDisappear() {
        super.viewWillDisappear(); cpuTrend.clearHover(); netTrend.clearHover()
        visibilityTimer?.invalidate(); visibilityTimer = nil; processes.release(processConsumer)
    }
    private var isVisible: Bool {
        view.window?.isVisible == true && view.window?.isMiniaturized == false && !view.isHiddenOrHasHiddenAncestor && !NSApp.isHidden
    }
    @objc private func monitorChanged(_ note: Notification) {
        if isVisible, note.userInfo?["sessionID"] as? UUID == sessionProvider()?.id { update() }
    }
    @objc private func processesChanged(_ note: Notification) {
        if isVisible, note.userInfo?["sessionID"] as? UUID == sessionProvider()?.id { renderProcesses() }
    }
    @objc private func togglesChanged() {
        historySection.isHidden = historyToggle.state != .on
        details.isHidden = detailsToggle.state != .on
        processSection.isHidden = processToggle.state != .on
        if historySection.isHidden { cpuTrend.clearHover(); netTrend.clearHover() }
        update()
    }
    @objc func updateProcesses() {
        processes.observe(isVisible && processToggle.state == .on ? sessionProvider() : nil, consumer: processConsumer)
        if processToggle.state == .on { renderProcesses() }
    }
    private func renderProcesses() {
        guard let session = sessionProvider() else { processRows.stringValue = "—"; processStatus.stringValue = "—"; processOverview.update([]); return }
        let snapshot = processes.snapshot(for: session)
        guard session.canOpenSFTP || snapshot.isSynthetic else {
            processOverview.update([])
            processRows.stringValue = "—"; processStatus.stringValue = toolText("请选择已连接的 SSH 会话", "Select a connected SSH session"); return
        }
        let sorted = snapshot.entries.sorted {
            if processSort.selectedSegment == 1 {
                return $0.memoryKiB == $1.memoryKiB ? $0.pid < $1.pid : $0.memoryKiB > $1.memoryKiB
            }
            return $0.cpu == $1.cpu ? $0.pid < $1.pid : $0.cpu > $1.cpu
        }
        processOverview.update(sorted)
        processRows.stringValue = sorted.prefix(10).map {
            let command = $0.command.split(separator: " ").first.map(String.init) ?? $0.command
            return String($0.pid) + "  " + String(format: "%.1f%%", $0.cpu) + "  " + MetricFormat.bytes($0.memoryKiB * 1024) + "  " + (command as NSString).lastPathComponent
        }.joined(separator: "\n")
        processRows.maximumNumberOfLines = 10; processRows.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular); processRows.lineBreakMode = .byTruncatingMiddle
        processStatus.stringValue = snapshot.error ?? snapshot.updatedAt.map {
            "CPU (ps) · RSS · " + DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium)
        } ?? toolText("采集中…", "Loading…")
    }
    @objc func update() {
        let session = sessionProvider()
        cpuTrend.sourceID = session.map { $0.id.uuidString + $0.monitoringGeneration.uuidString }; netTrend.sourceID = cpuTrend.sourceID
        cpuTrend.samplingInterval = Double(ResourceMonitorPreferences.shared.interval); netTrend.samplingInterval = cpuTrend.samplingInterval
        guard let session else {
            systemLabel.stringValue = ""; cpuValue.stringValue = "—"; memoryOverview.update(nil); networkOverview.update(nil, rate: nil)
            host.stringValue = toolText("请选择已连接的 SSH 会话", "Select a connected SSH session")
            cpuDetails.stringValue = "—"; memoryDetails.stringValue = "—"; ioDetails.stringValue = "—"; coreUsage.cores = []; loadTrend.points = []; loadTrend.isHidden = true
            state.stringValue = "—"; metrics.stringValue = "—"; network.stringValue = "—"; details.stringValue = "—"
            cpuTrend.points = []; netTrend.points = []; netTrend.interfaceName = nil
            interface.removeAllItems(); interface.isEnabled = false; renderDisks([]); diskStatus.stringValue = "—"
            settings.updateConnection(endpoint: nil, status: L10n.text("common.not_connected"), state: .idle, dimensions: nil)
            settings.update(ResourceMonitorPresentation(), endpoint: nil); updateProcesses(); return
        }
        let p = monitoring.presentation(for: session)
        settings.updateConnection(endpoint: session.monitoringEndpointLabel, status: session.statusText, state: session.state, dimensions: session.statusPresentation.dimensions)
        settings.updateSessionStatus(session.statusPresentation); settings.update(p, endpoint: session.monitoringEndpointLabel)
        host.stringValue = (p.sample?.hostname ?? session.displayName) + "\n" + session.monitoringEndpointLabel + "\n" + toolText("保存入口：", "Saved entry: ") + session.displayName
        host.toolTip = host.stringValue
        let collection = !monitoring.isMonitoringEnabled ? toolText("监控已暂停", "Monitoring paused")
            : p.collectionError.map { toolText("采集失败：", "Collection failed: ") + $0 }
            ?? (p.isStale ? toolText("数据已过期", "Data stale") : p.updatedAt.map { toolText("更新于 ", "Updated ") + DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium) } ?? p.message)
        state.stringValue = session.statusText + "\n" + collection
        if p.message.hasPrefix("OFFLINE") { state.stringValue += "\nOFFLINE · Synthetic preview" }
        state.maximumNumberOfLines = 3; state.toolTip = state.stringValue
        let minutes = [1.0, 5, 15][max(0, duration.selectedSegment)]
        cpuTrend.minutes = minutes; netTrend.minutes = minutes; cpuTrend.points = p.history.points
        guard let sample = p.sample else {
            systemLabel.stringValue = ""; cpuValue.stringValue = "—"; memoryOverview.update(nil); networkOverview.update(nil, rate: nil)
            cpuDetails.stringValue = "采集中或不支持"; memoryDetails.stringValue = "—"; ioDetails.stringValue = "—"; coreUsage.cores = []; loadTrend.points = []; loadTrend.isHidden = true
            metrics.stringValue = "CPU — · RAM — · Swap —"; network.stringValue = "—"; details.stringValue = p.message
            interface.removeAllItems(); interface.isEnabled = false
            netTrend.points = []; netTrend.interfaceName = nil; renderDisks([]); diskStatus.stringValue = "—"
            updateProcesses(); return
        }
        metrics.stringValue = "CPU " + MetricFormat.percent(p.cpuPercent) + "   RAM " + MetricFormat.percent(sample.memoryPercent)
            + "\n" + MetricFormat.bytes(sample.memoryUsedKiB * 1024) + " / " + MetricFormat.bytes(sample.memoryTotalKiB * 1024)
            + "\nSwap " + (sample.swapTotalKiB == 0 ? toolText("未启用", "Disabled") : MetricFormat.percent(sample.swapPercent))
        systemLabel.stringValue = sample.systemName ?? (sample.platform == .linux ? "Linux" : "macOS")
        cpuValue.stringValue = MetricFormat.percent(p.cpuPercent)
        memoryOverview.update(sample)
        cpuDetails.stringValue = (sample.cpuModel ?? "CPU 型号未提供") + "\n" + String(sample.cpuCount) + " 核"
            + "\n温度 " + (sample.temperatureCelsius.map { String(format: "%.1f °C", $0) } ?? "不支持")
            + "\n负载 1/5/15m：" + sample.load.map { String(format: "%.2f", $0) }.joined(separator: " / ")
            + "\n" + (p.cpuBreakdown.map { "用户 / 系统 / IO 等待：" + $0.map { MetricFormat.percent($0) }.joined(separator: " / ") } ?? "等待 CPU 采样")
            + "\n" + sample.uptimeLabel
        if let parts = p.detailedCPUBreakdown {
            cpuDetails.stringValue = (sample.cpuModel ?? "CPU 型号未提供") + "\n" + String(sample.cpuCount) + " 核 · " + (sample.temperatureCelsius.map { String(format: "%.1f °C", $0) } ?? "温度不支持") + "\n" + zip(["User", "System", "Nice", "IOWait", "Steal"], parts).map { $0 + " " + String(format: "%.0f%%", $1) }.joined(separator: " · ")
        }
        coreUsage.cores = p.perCorePercent.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { ($0.key, $0.value) }
        loadTrend.points = p.history.points; loadTrend.isHidden = p.history.points.allSatisfy { $0.load.isEmpty }
        memoryDetails.stringValue = "已用 " + MetricFormat.bytes(sample.memoryUsedKiB * 1024) + " / " + MetricFormat.bytes(sample.memoryTotalKiB * 1024)
            + "\n可用 " + MetricFormat.bytes((sample.memoryTotalKiB - sample.memoryUsedKiB) * 1024)
            + "\n空闲 " + (sample.memoryFreeKiB.map { MetricFormat.bytes($0 * 1024) } ?? "不支持")
            + " · 缓存 " + (sample.memoryCacheKiB.map { MetricFormat.bytes($0 * 1024) } ?? "不支持")
            + "\nSwap " + MetricFormat.bytes(sample.swapUsedKiB * 1024) + " / " + MetricFormat.bytes(sample.swapTotalKiB * 1024)
            + "\n可用内存包含可回收缓存，数值不应相加。" + (sample.memoryIsEstimated ? " 当前为旧内核估算。" : "")
        ioDetails.stringValue = p.blockRates.sorted { $0.key < $1.key }.map { name, rate in
            let activity = p.diskActivity[name]
            return name + " · 读 " + MetricFormat.rate(rate.received) + " · 写 " + MetricFormat.rate(rate.sent)
                + "\nIOPS " + (activity.map { String(format: "%.1f", $0.operationsPerSecond) } ?? "不支持")
                + " · 平均延迟 " + (activity?.averageMilliseconds.map { String(format: "%.2f ms", $0) } ?? "—")
        }.joined(separator: "\n")
        if ioDetails.stringValue.isEmpty { ioDetails.stringValue = "磁盘 IO：等待采样或不支持" }
        let chosen = UserDefaults.standard.string(forKey: "Docklark.NetworkInterface." + session.monitoringEndpointLabel) ?? sample.defaultInterface
        let names = sample.networkInterfaces.map(\.name)
        if Array(interface.itemTitles.dropFirst()) != names || interface.numberOfItems == 0 {
            interface.removeAllItems(); interface.addItem(withTitle: toolText("选择网卡…", "Choose interface…")); interface.addItems(withTitles: names)
        }
        if let chosen, names.contains(chosen) { interface.selectItem(withTitle: chosen) } else { interface.selectItem(at: 0) }
        interface.isEnabled = !names.isEmpty
        let net = sample.networkInterfaces.first { $0.name == chosen }, rate = chosen.flatMap { p.networkRates[$0] }
        networkOverview.update(net, rate: rate)
        network.stringValue = "↓ " + MetricFormat.rate(rate?.received) + "   ↑ " + MetricFormat.rate(rate?.sent)
            + (net.map { "\n累计接收 " + MetricFormat.bytes($0.received) + "\n累计发送 " + MetricFormat.bytes($0.sent)
                + ($0.addresses.isEmpty ? "" : "\n" + $0.addresses.joined(separator: "\n")) } ?? "")
        netTrend.interfaceName = chosen; netTrend.points = chosen.flatMap { p.networkHistory[$0]?.points } ?? []
        let filesystems = sample.filesystems.filter { allMounts.state == .on || !$0.isAuxiliary }
        renderDisks(allMounts.state == .on ? filesystems : Array((filesystems.first(where: { $0.mount == "/" }).map { [$0] } ?? Array(filesystems.prefix(1)))))
        diskStatus.stringValue = p.filesystemError.map { toolText("容量已过期：", "Capacity stale: ") + $0 }
            ?? p.filesystemUpdatedAt.map { toolText("容量更新 ", "Capacity updated ") + DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium) }
            ?? toolText("容量采集中或不支持（每 30 秒）", "Capacity collecting or unsupported (30s)")
        let cores = p.perCorePercent.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { $0.key + " " + MetricFormat.percent($0.value) }.joined(separator: " · ")
        let io = p.blockRates.sorted { $0.key < $1.key }.map { $0.key + " R " + MetricFormat.rate($0.value.received) + " W " + MetricFormat.rate($0.value.sent) }.joined(separator: "\n")
        details.stringValue = toolText("数据来自 SSH 登录入口，不跟随嵌套 SSH。", "Metrics describe the SSH entry host, not nested SSH.")
            + "\n" + (sample.platform == .linux ? toolText("内存已用 = 总量 − 可用；可回收缓存属于可用内存。", "Used RAM = total − available; reclaimable cache is available.") : toolText("内存使用量来自 macOS 主机采集。", "Memory usage is collected from the macOS host."))
            + (sample.memoryIsEstimated ? toolText(" 当前为兼容旧内核的估算值。", " Estimated for this older kernel.") : "")
            + "\n" + toolText("进程 CPU 为 ps 口径，RSS 为常驻内存。", "Process CPU uses ps accounting; RSS is resident memory.")
            + "\n" + cores + "\n" + (p.cpuBreakdown.map { toolText("用户／系统／IO 等待：", "User / system / IO wait: ") + $0.map { MetricFormat.percent($0) }.joined(separator: " / ") } ?? "")
            + "\n" + (sample.temperatureCelsius.map { String(format: "%.1f °C", $0) } ?? toolText("温度：不支持", "Temperature: unsupported"))
            + "\nLoad " + sample.load.map { String(format: "%.2f", $0) }.joined(separator: " / ") + " · " + sample.uptimeLabel
            + "\n" + (net?.addresses.joined(separator: "\n") ?? "") + "\n" + io
        updateProcesses()
    }
    private func renderDisks(_ values: [FilesystemUsage]) {
        displayedDisks = values
        disks.arrangedSubviews.forEach { disks.removeArrangedSubview($0); $0.removeFromSuperview() }
        let presentation = sessionProvider().map { monitoring.presentation(for: $0) } ?? ResourceMonitorPresentation()
        for disk in values {
            let field = StorageOverviewView(disk, presentation: presentation)
            disks.addArrangedSubview(field); field.widthAnchor.constraint(equalTo: disks.widthAnchor).isActive = true
        }
    }
    @objc private func selectInterface() {
        guard let session = sessionProvider(), interface.indexOfSelectedItem > 0, let name = interface.titleOfSelectedItem else { return }
        UserDefaults.standard.set(name, forKey: "Docklark.NetworkInterface." + session.monitoringEndpointLabel); update()
    }
}
