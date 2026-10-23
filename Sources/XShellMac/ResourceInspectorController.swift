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
final class MetricTrendView: NSView {
    var points: [MetricsHistoryPoint] = [] { didSet { needsDisplay = true } }
    var minutes: Double = 5 { didSet { needsDisplay = true } }
    var network = false
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        heightAnchor.constraint(equalToConstant: 112).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        let plot = bounds.insetBy(dx: 12, dy: 20)
        let now = Date()
        let start = now.addingTimeInterval(-minutes * 60)
        let visible = points.filter { $0.date >= start }
        let series =
            network ? [visible.map(\.received), visible.map(\.sent)] : [visible.map(\.cpu), visible.map(\.memory)]
        let upper = network ? max(1, series.flatMap { $0.compactMap { $0 } }.max() ?? 1) : 100
        NSColor.separatorColor.setStroke()
        for fraction in [0.0, 0.5, 1] {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: plot.minX, y: plot.minY + fraction * plot.height))
            line.line(to: NSPoint(x: plot.maxX, y: plot.minY + fraction * plot.height))
            line.lineWidth = 0.5
            line.stroke()
        }
        for (index, values) in series.enumerated() {
            let path = NSBezierPath()
            var last: Date?
            for (point, value) in zip(visible, values) {
                guard let value else {
                    last = nil
                    continue
                }
                let location = NSPoint(
                    x: plot.minX + point.date.timeIntervalSince(start) / (minutes * 60) * plot.width,
                    y: plot.minY + min(1, max(0, value / upper)) * plot.height)
                if let last, point.date.timeIntervalSince(last) < 90 {
                    path.line(to: location)
                } else {
                    path.move(to: location)
                }
                last = point.date
            }
            if index == 1 { path.setLineDash([4, 3], count: 2, phase: 0) }
            (index == 0 ? NSColor.systemBlue : NSColor.systemOrange).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
        let text = network ? "↓ RX  /  ↑ TX · " + MetricFormat.rate(upper) : "CPU / RAM · 0–100%"
        (text as NSString).draw(
            at: NSPoint(x: 12, y: 3),
            withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor])
        setAccessibilityLabel(text + toolText("，最近 ", ", last ") + String(Int(minutes)) + toolText(" 分钟", " minutes"))
    }
}

@MainActor
final class ResourceInspectorController: NSViewController {
    let demandID = UUID()
    var sessionProvider: () -> SSHSession?
    private let host = NSTextField(wrappingLabelWithString: "")
    private let metrics = NSTextField(wrappingLabelWithString: "")
    private let disks = NSTextField(wrappingLabelWithString: "")
    private let networkInfo = NSTextField(wrappingLabelWithString: "")
    private let interface = NSPopUpButton()
    private let duration = NSSegmentedControl(
        labels: ["1m", "5m", "15m"], trackingMode: .selectOne, target: nil, action: nil)
    private let cpuTrend = MetricTrendView(frame: .zero)
    private let netTrend = MetricTrendView(frame: .zero)
    private let allMounts = NSButton(
        checkboxWithTitle: toolText("显示全部挂载点", "Show all mounts"), target: nil, action: nil)
    private let settings = ResourceMonitorBar()
    init(sessionProvider: @escaping () -> SSHSession?) {
        self.sessionProvider = sessionProvider
        super.init(nibName: nil, bundle: nil)
        view = ToolPanelSurface(frame: NSRect(x: 0, y: 0, width: 360, height: 650))
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        let document = ToolDocumentView()
        scroll.documentView = document
        pin(scroll, to: view)
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        document.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -12),
        ])
        host.font = .systemFont(ofSize: 13, weight: .semibold)
        host.isSelectable = true
        for field in [metrics, disks, networkInfo] {
            field.isSelectable = true
            field.font = .systemFont(ofSize: 12)
        }
        duration.selectedSegment = 1
        duration.target = self
        duration.action = #selector(update)
        interface.target = self
        interface.action = #selector(selectInterface)
        interface.setAccessibilityLabel(toolText("监控网卡", "Monitored interface"))
        allMounts.target = self
        allMounts.action = #selector(update)
        netTrend.network = true
        for item: NSView in [
            host, duration, cpuTrend, metrics, label(toolText("主机网络", "Host network")), interface, netTrend,
            networkInfo, label(toolText("磁盘与设备 IO", "Filesystems and device IO")), allMounts, disks, settings,
        ] {
            stack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        settings.onRefresh = { [weak self] in
            if let s = self?.sessionProvider() { SessionMonitoringService.shared.monitor(for: s).refreshNow() }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(update), name: SessionMonitoringService.changed, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("Use init(sessionProvider:)") }
    override func viewDidAppear() {
        super.viewDidAppear()
        update()
    }
    override func viewWillDisappear() {
        super.viewWillDisappear()
        SessionMonitoringService.shared.release(demandID)
    }
    @objc func update() {
        let session = sessionProvider()
        let visible =
            view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor && view.window?.isMiniaturized == false
        SessionMonitoringService.shared.setDemand(demandID, session: session, visible: visible)
        guard let session else {
            host.stringValue = toolText("请选择已连接的 SSH 会话", "Select an existing SSH session")
            return
        }
        let p = SessionMonitoringService.shared.presentation(for: session)
        host.stringValue =
            session.displayName + "\nSSH " + session.monitoringEndpointLabel + "\n" + (p.sample?.hostname ?? p.message)
            + (p.isStale ? toolText(" · 已过期", " · Stale") : "")
            + (p.message.hasPrefix("OFFLINE") ? "\nOFFLINE · Synthetic preview" : "")
        settings.update(p, endpoint: session.endpointLabel)
        let minutes = [1.0, 5, 15][max(0, duration.selectedSegment)]
        cpuTrend.minutes = minutes
        netTrend.minutes = minutes
        cpuTrend.points = p.history.points
        guard let sample = p.sample else {
            metrics.stringValue = p.message
            disks.stringValue = "—"
            networkInfo.stringValue = "—"
            cpuTrend.points = []
            netTrend.points = []
            return
        }
        let saved = UserDefaults.standard.string(forKey: "Docklark.NetworkInterface." + session.endpointLabel)
        let chosen = saved ?? sample.defaultInterface
        let names = sample.networkInterfaces.map(\.name)
        interface.removeAllItems()
        interface.addItem(withTitle: toolText("选择网卡…", "Choose interface…"))
        interface.addItems(withTitles: names)
        if let chosen, names.contains(chosen) { interface.selectItem(withTitle: chosen) }
        let net = sample.networkInterfaces.first { $0.name == chosen }
        let rate = chosen.flatMap { p.networkRates[$0] }
        interface.isEnabled = !names.isEmpty
        networkInfo.stringValue =
            "↓ " + MetricFormat.rate(rate?.received) + "   ↑ " + MetricFormat.rate(rate?.sent) + "\n"
            + toolText("网卡累计：", "Interface totals: ")
            + (net.map { "↓ " + MetricFormat.bytes($0.received) + "  ↑ " + MetricFormat.bytes($0.sent) } ?? "—") + "\n"
            + (net?.addresses.joined(separator: "\n") ?? toolText("地址不可用", "Addresses unavailable"))
        if names.isEmpty {
            networkInfo.stringValue = toolText(
                "网卡统计不支持或没有可读接口", "Interface statistics unsupported or no readable interfaces")
        } else if net == nil {
            networkInfo.stringValue = toolText("请选择监控网卡", "Choose the interface to monitor")
        }
        netTrend.points = chosen.flatMap { p.networkHistory[$0]?.points } ?? []
        let breakdown =
            p.cpuBreakdown.map {
                toolText("用户 / 系统 / IO 等待：", "User / system / IO wait: ")
                    + $0.map { MetricFormat.percent($0) }.joined(separator: " / ")
            } ?? ""
        metrics.stringValue =
            "CPU " + MetricFormat.percent(p.cpuPercent) + "   RAM " + MetricFormat.percent(sample.memoryPercent) + "\n"
            + MetricFormat.bytes(sample.memoryUsedKiB * 1024) + " / " + MetricFormat.bytes(sample.memoryTotalKiB * 1024)
            + "\nSwap "
            + (sample.swapTotalKiB == 0 ? toolText("未启用", "Disabled") : MetricFormat.percent(sample.swapPercent)) + "\n"
            + breakdown + "\n"
            + (p.perCorePercent.isEmpty
                ? (sample.perCoreTicks.isEmpty
                    ? toolText("分核统计：不支持", "Per-core statistics: unsupported")
                    : toolText("分核统计：采样中", "Per-core statistics: sampling"))
                : p.perCorePercent.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map {
                    $0.key + " " + MetricFormat.percent($0.value)
                }.joined(separator: " · ")) + "\n"
            + (sample.temperatureCelsius.map { String(format: "%.1f °C", $0) }
                ?? toolText("温度：不支持", "Temperature: unsupported")) + "\nLoad "
            + sample.load.map { String(format: "%.2f", $0) }.joined(separator: " / ") + " · " + sample.uptimeLabel
        let fs = sample.filesystems.filter { allMounts.state == .on || !$0.isAuxiliary }
        disks.stringValue =
            fs.map { f in
                let warning = f.usedPercent >= 90 || (f.inodePercent ?? 0) >= 90 ? "⚠ " : ""
                return warning + f.mount + " · " + MetricFormat.percent(f.usedPercent) + "\n"
                    + MetricFormat.bytes(f.availableKiB * 1024) + toolText(" 可用 / ", " free / ")
                    + MetricFormat.bytes(f.totalKiB * 1024) + " · inode " + MetricFormat.percent(f.inodePercent)
            }.joined(separator: "\n\n") + "\n\n"
            + p.blockRates.sorted { $0.key < $1.key }.map {
                $0.key + " R " + MetricFormat.rate($0.value.received) + " W " + MetricFormat.rate($0.value.sent)
            }.joined(separator: "\n")
        if p.blockRates.isEmpty {
            disks.stringValue +=
                "\n"
                + (sample.blockDevices.isEmpty
                    ? toolText("设备 IO：不支持", "Device IO: unsupported") : toolText("设备 IO：采样中", "Device IO: sampling"))
        }
        if let error = p.filesystemError { disks.stringValue += "\n" + toolText("容量已过期：", "Capacity stale: ") + error }
        if let date = p.filesystemUpdatedAt {
            disks.stringValue += "\n" + DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .medium)
        }
        if fs.isEmpty {
            disks.stringValue = toolText("容量采集中或不支持（每 30 秒）", "Capacity collecting or unsupported (30-second refresh)")
        }
    }
    @objc private func selectInterface() {
        guard let session = sessionProvider(), interface.indexOfSelectedItem > 0,
            let name = interface.titleOfSelectedItem
        else { return }
        UserDefaults.standard.set(name, forKey: "Docklark.NetworkInterface." + session.endpointLabel)
        update()
    }
}
