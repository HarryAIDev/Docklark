import AppKit
import SessionCore

@MainActor
final class ProcessOverviewView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var entries: [RemoteProcessEntry] = []
    override init(frame: NSRect) {
        super.init(frame: frame); table.delegate = self; table.dataSource = self; table.rowHeight = 21; table.style = .fullWidth
        table.columnAutoresizingStyle = .noColumnAutoresizing; table.intercellSpacing = NSSize(width: 3, height: 2)
        for (key, title, width) in [("pid", "PID", 43.0), ("name", "进程", 80.0), ("user", "用户", 50.0), ("cpu", "CPU%", 45.0), ("memory", "内存", 60.0)] {
            let col = NSTableColumn(identifier: .init(key)); col.title = title; col.width = width; col.minWidth = 25; table.addTableColumn(col)
        }
        table.identifier = .init("Docklark.Resources.TopProcesses")
        scroll.documentView = table; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true
        scroll.heightAnchor.constraint(equalToConstant: 256).isActive = true; pin(scroll, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override func layout() {
        super.layout()
        let width = max(140, scroll.contentSize.width)
        let shares = [0.17, 0.28, 0.17, 0.16, 0.22]
        for (column, share) in zip(table.tableColumns, shares) {
            let value = max(25, width * share - 5)
            if abs(column.width - value) > 0.5 { column.width = value }
        }
        table.setFrameSize(NSSize(width: width, height: table.frame.height))
    }
    func update(_ values: [RemoteProcessEntry]) { entries = Array(values.prefix(10)); table.reloadData() }
    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row], value: String
        switch column?.identifier.rawValue {
        case "pid": value = String(entry.pid)
        case "name": value = ((entry.command.split(separator: " ").first.map(String.init) ?? entry.command) as NSString).lastPathComponent
        case "user": value = entry.user
        case "memory": value = MetricFormat.bytes(entry.memoryKiB * 1024)
        default: value = String(format: "%.1f", entry.cpu)
        }
        let field = NSTextField(labelWithString: value); field.font = .monospacedDigitSystemFont(ofSize: 9, weight: .regular); field.lineBreakMode = .byTruncatingMiddle; field.toolTip = entry.command + "\n用户 " + entry.user; return field
    }
}

@MainActor
final class MetricDonutView: NSView {
    var segments: [(Double, NSColor)] = [] { didSet { needsDisplay = true } }
    var centerText = "" { didSet { needsDisplay = true; setAccessibilityValue(centerText) } }
    let diameter: CGFloat
    init(diameter: CGFloat = 112) {
        self.diameter = diameter; super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.image); setAccessibilityLabel("指标占比")
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }
    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY), radius = max(1, min(bounds.width, bounds.height) / 2 - 10)
        let background = NSBezierPath(); background.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        background.lineWidth = diameter < 90 ? 9 : 14; NSColor.quaternaryLabelColor.setStroke(); background.stroke()
        let sum = segments.reduce(0) { $0 + max(0, $1.0) }
        var angle: CGFloat = 90
        if sum > 0 {
            for (value, color) in segments where value > 0 {
                let extent = CGFloat(value / sum) * 360, gap = min(3, extent / 4)
                let path = NSBezierPath(); path.appendArc(withCenter: center, radius: radius, startAngle: angle - gap, endAngle: angle - extent + gap, clockwise: true)
                path.lineWidth = background.lineWidth; path.lineCapStyle = .round; color.setStroke(); path.stroke(); angle -= extent
            }
        }
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center
        let text = NSAttributedString(string: centerText, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph])
        let size = text.boundingRect(with: NSSize(width: diameter - 28, height: 80), options: .usesLineFragmentOrigin).size
        text.draw(in: NSRect(x: bounds.midX - (diameter - 28) / 2, y: bounds.midY - size.height / 2, width: diameter - 28, height: size.height))
    }
}

@MainActor
final class MemoryOverviewView: NSView {
    private let ring = MetricDonutView()
    private let legend = NSTextField(wrappingLabelWithString: "等待内存采样")
    private let swap = NSProgressIndicator()
    private let swapText = NSTextField(labelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        legend.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); legend.isSelectable = true
        ring.widthAnchor.constraint(equalToConstant: 112).isActive = true; ring.heightAnchor.constraint(equalToConstant: 112).isActive = true
        let row = NSStackView(views: [ring, legend]); row.spacing = 10
        swap.isIndeterminate = false; swap.minValue = 0; swap.maxValue = 100; swap.style = .bar; swap.controlSize = .small
        swapText.font = .systemFont(ofSize: 10); note.font = .systemFont(ofSize: 10); note.textColor = .secondaryLabelColor
        let root = NSStackView(views: [row, swapText, swap, note]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 6
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }; pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func update(_ sample: RemoteMetricsSample?) {
        guard let sample else { ring.segments = []; ring.centerText = "—"; legend.stringValue = "等待内存采样"; swapText.stringValue = "Swap —"; swap.isHidden = true; note.stringValue = ""; return }
        swap.isHidden = false
        let available = sample.memoryTotalKiB - sample.memoryUsedKiB
        let cache = min(available, sample.memoryCacheKiB ?? 0), other = available - cache
        ring.segments = [(Double(sample.memoryUsedKiB), .systemPink), (Double(cache), .systemGray), (Double(other), .tertiaryLabelColor)]
        ring.centerText = "总量\n" + MetricFormat.bytes(sample.memoryTotalKiB * 1024)
        legend.stringValue = "已用 " + MetricFormat.bytes(sample.memoryUsedKiB * 1024) + "\n" + MetricFormat.percent(sample.memoryPercent)
            + "\n\n可回收 " + (sample.memoryCacheKiB == nil ? "未提供" : MetricFormat.bytes(cache * 1024)) + "\n其他可用 " + MetricFormat.bytes(other * 1024)
        swap.doubleValue = sample.swapPercent ?? 0
        swapText.stringValue = sample.swapTotalKiB == 0 ? "交换空间未启用" : "Swap " + MetricFormat.bytes(sample.swapUsedKiB * 1024) + " / " + MetricFormat.bytes(sample.swapTotalKiB * 1024)
        note.stringValue = "已用 = 总量 − 可用。缓存属于可用内存。" + (sample.memoryIsEstimated ? " 当前为旧内核估算。" : "")
        setAccessibilityLabel("内存利用"); setAccessibilityValue(legend.stringValue + " " + swapText.stringValue)
    }
}

@MainActor
final class NetworkOverviewView: NSView {
    private let name = NSTextField(labelWithString: "—")
    private let addresses = NSTextField(wrappingLabelWithString: "")
    private let rates = NSTextField(wrappingLabelWithString: "—")
    private let totals = NSTextField(wrappingLabelWithString: "—")
    private let ring = MetricDonutView(diameter: 64)
    override init(frame: NSRect) {
        super.init(frame: frame)
        name.font = .systemFont(ofSize: 11, weight: .semibold); addresses.font = .systemFont(ofSize: 10); addresses.textColor = .secondaryLabelColor; addresses.maximumNumberOfLines = 2
        for field in [rates, totals] { field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium); field.isSelectable = true }
        ring.widthAnchor.constraint(equalToConstant: 64).isActive = true; ring.heightAnchor.constraint(equalToConstant: 64).isActive = true
        let row = NSStackView(views: [rates, ring, totals]); row.spacing = 7; row.distribution = .fill
        rates.setContentHuggingPriority(.defaultLow, for: .horizontal); totals.alignment = .right
        let root = NSStackView(views: [name, addresses, row]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 6
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }; pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func update(_ interface: NetworkInterfaceCounters?, rate: NetworkRate?) {
        name.stringValue = interface?.name ?? "等待网卡采样"
        addresses.stringValue = interface?.addresses.joined(separator: " · ") ?? ""
        rates.stringValue = "↑ " + MetricFormat.rate(rate?.sent) + "\n\n↓ " + MetricFormat.rate(rate?.received)
        totals.stringValue = interface.map { "↑ " + MetricFormat.bytes($0.sent) + "\n\n↓ " + MetricFormat.bytes($0.received) } ?? "—"
        ring.segments = interface.map { [(Double($0.sent), NSColor.systemOrange), (Double($0.received), .systemCyan)] } ?? []
        ring.setAccessibilityLabel("累计上传下载占比")
        ring.centerText = ""
    }
}

@MainActor
final class StorageOverviewView: NSView {
    init(_ disk: FilesystemUsage, presentation: ResourceMonitorPresentation) {
        super.init(frame: .zero)
        let title = NSTextField(labelWithString: disk.device); title.font = .monospacedSystemFont(ofSize: 11, weight: .medium); title.lineBreakMode = .byTruncatingMiddle
        let used = disk.usedKiB.map { MetricFormat.bytes($0 * 1024) } ?? MetricFormat.percent(disk.usedPercent)
        let amount = NSTextField(labelWithString: used + " / " + MetricFormat.bytes(disk.totalKiB * 1024)); amount.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular); amount.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [title, NSView(), amount]); heading.spacing = 6
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let progress = NSProgressIndicator(); progress.isIndeterminate = false; progress.minValue = 0; progress.maxValue = 100; progress.doubleValue = disk.usedKiB.map { Double($0) / Double(disk.totalKiB) * 100 } ?? disk.usedPercent; progress.style = .bar
        let path = NSTextField(wrappingLabelWithString: disk.mount + " · " + (disk.fileSystemType ?? "文件系统未知")); path.font = .systemFont(ofSize: 10); path.textColor = .secondaryLabelColor; path.isSelectable = true
        let reserved = disk.usedKiB.flatMap { used in used <= disk.totalKiB - disk.availableKiB ? disk.totalKiB - disk.availableKiB - used : nil } ?? 0
        let free = NSTextField(wrappingLabelWithString: "可用 " + MetricFormat.bytes(disk.availableKiB * 1024) + (reserved > 0 ? " · 保留 " + MetricFormat.bytes(reserved * 1024) : "") + " · inode " + MetricFormat.percent(disk.inodePercent)); free.font = .systemFont(ofSize: 10)
        let device = (disk.device as NSString).lastPathComponent
        let rate = presentation.blockRates[device], activity = presentation.diskActivity[device]
        let counters = presentation.sample?.blockDevices.first { $0.name == device }
        let io = NSTextField(wrappingLabelWithString: ""); io.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular); io.isSelectable = true
        if counters != nil {
            let rLatency = activity?.readLatencyMilliseconds.map { String(format: "%.2f ms", $0) } ?? "—"
            let wLatency = activity?.writeLatencyMilliseconds.map { String(format: "%.2f ms", $0) } ?? "—"
            io.stringValue = "      速度            延迟       IOPS\n读 " + MetricFormat.rate(rate?.received) + "   " + rLatency + "   " + (activity?.readOperationsPerSecond.map { String(format: "%.1f", $0) } ?? "—")
                + "\n写 " + MetricFormat.rate(rate?.sent) + "   " + wLatency + "   " + (activity?.writeOperationsPerSecond.map { String(format: "%.1f", $0) } ?? "—")
                + "\n累计读 " + MetricFormat.bytes(counters!.readBytes) + " · 写 " + MetricFormat.bytes(counters!.writtenBytes)
        } else { io.stringValue = "此挂载点没有可关联的块设备 IO 数据。" }
        let root = NSStackView(views: [heading, progress, path, free, io]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 7
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }; pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
}
