import AppKit
import SessionCore

@MainActor
final class ResourceMetricCard: NSBox {
    init(_ title: String, symbol: String, views: [NSView]) {
        super.init(frame: .zero)
        boxType = .custom; titlePosition = .noTitle; borderType = .lineBorder
        borderColor = .separatorColor; fillColor = .controlBackgroundColor; cornerRadius = 9
        contentViewMargins = NSSize(width: 10, height: 10)
        let content = NSStackView(views: views); content.orientation = .vertical; content.alignment = .leading; content.spacing = 7; content.detachesHiddenViews = true
        for view in views { view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        let disclosure = ActionButton(title) { content.isHidden.toggle() }
        disclosure.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil); disclosure.imagePosition = .imageLeading
        disclosure.toolTip = toolText("点击折叠或展开此卡片", "Click to collapse or expand this card")
        disclosure.bezelStyle = .recessed; disclosure.font = .systemFont(ofSize: 12, weight: .semibold)
        let stack = NSStackView(views: [disclosure, content]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8; stack.detachesHiddenViews = true
        content.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if let container = contentView { pin(stack, to: container, inset: 10) }
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
}

@MainActor
final class CoreUsageView: NSView {
    var cores: [(String, Double)] = [] { didSet { invalidateIntrinsicContentSize(); needsDisplay = true; setAccessibilityValue(cores.map { $0.0 + " " + MetricFormat.percent($0.1) }.joined(separator: ", ")) } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: cores.isEmpty ? 0 : CGFloat((min(32, cores.count) + 1) / 2) * 20) }
    override func draw(_ dirtyRect: NSRect) {
        let cell = bounds.width / 2
        for (index, core) in cores.prefix(32).enumerated() {
            let x = CGFloat(index % 2) * cell, y = bounds.height - CGFloat(index / 2 + 1) * 20
            let frame = NSRect(x: x, y: y + 3, width: max(1, cell - 10), height: 14)
            NSColor.quaternaryLabelColor.setFill(); NSBezierPath(roundedRect: frame, xRadius: 3, yRadius: 3).fill()
            let progress = NSRect(x: frame.minX, y: frame.minY, width: frame.width * min(100, max(0, core.1)) / 100, height: frame.height)
            (core.1 >= 90 ? NSColor.systemOrange : NSColor.controlAccentColor.withAlphaComponent(0.5)).setFill(); NSBezierPath(roundedRect: progress, xRadius: 3, yRadius: 3).fill()
            (core.0 + " " + String(format: "%.0f%%", core.1) as NSString).draw(at: NSPoint(x: x + 4, y: y + 3), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.labelColor])
        }
    }
}

@MainActor
final class LoadTrendView: NSView {
    var points: [MetricsHistoryPoint] = [] { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 90) }
    override func draw(_ dirtyRect: NSRect) {
        let end = Date(), start = end.addingTimeInterval(-300)
        let values = points.filter { $0.date >= start }
        let upper = max(1, (values.flatMap(\.load).max() ?? 1) * 1.1)
        let area = bounds.insetBy(dx: 6, dy: 14)
        NSColor.separatorColor.setStroke(); NSBezierPath.strokeLine(from: NSPoint(x: area.minX, y: area.minY), to: NSPoint(x: area.maxX, y: area.minY))
        for index in 0..<3 {
            let path = NSBezierPath(); path.lineWidth = 1.4; var previous: Date?
            for point in values {
                guard point.load.indices.contains(index) else { previous = nil; continue }
                let p = NSPoint(x: area.minX + point.date.timeIntervalSince(start) / 300 * area.width, y: area.minY + point.load[index] / upper * area.height)
                if let previous, point.date.timeIntervalSince(previous) < 30 { path.line(to: p) } else { path.move(to: p) }; previous = point.date
            }
            [NSColor.systemRed, .systemCyan, .systemYellow][index].setStroke(); path.stroke()
        }
        ("1m · 5m · 15m    最近 5 分钟" as NSString).draw(at: NSPoint(x: 6, y: 0), withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor])
    }
}

extension ResourceMonitorPresentation {
    func aiSnapshot(endpoint: String) -> String {
        guard let sample else { return "没有有效资源快照。" }
        let object: [String: Any] = ["target": endpoint, "collectedAt": updatedAt?.ISO8601Format() ?? "unknown", "stale": isStale,
            "collectionError": collectionError ?? "", "capacityCollectedAt": filesystemUpdatedAt?.ISO8601Format() ?? "unknown", "capacityError": filesystemError ?? "",
            "hostname": sample.hostname, "cpuPercent": cpuPercent as Any? ?? NSNull(), "cpuCores": sample.cpuCount,
            "load1_5_15": sample.load, "uptimeSeconds": sample.uptime,
            "memoryTotalKiB": sample.memoryTotalKiB, "memoryUsedKiB": sample.memoryUsedKiB, "memoryEstimated": sample.memoryIsEstimated,
            "filesystems": sample.filesystems.map { ["mount": $0.mount, "totalKiB": $0.totalKiB, "availableKiB": $0.availableKiB, "usedPercent": $0.usedPercent] as [String: Any] }]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "快照不可用"
    }
}
