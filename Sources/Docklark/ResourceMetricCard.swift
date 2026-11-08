import AppKit
import SessionCore

@MainActor
final class ResourceMetricCard: NSBox {
    init(_ title: String, symbol: String, views: [NSView], accent: NSColor = .controlAccentColor, open: (() -> Void)? = nil) {
        super.init(frame: .zero)
        boxType = .custom; titlePosition = .noTitle
        borderColor = .clear; borderWidth = 0; cornerRadius = 17
        // Cards are created outside drawing callbacks, including on each detail refresh.
        // Keep the blend dynamic so it resolves with the window, not the creation context.
        fillColor = NSColor(name: nil) { appearance in
            var color = NSColor.windowBackgroundColor
            appearance.performAsCurrentDrawingAppearance {
                color = NSColor.controlBackgroundColor.blended(withFraction: 0.07, of: .labelColor) ?? .windowBackgroundColor
            }
            return color
        }
        contentViewMargins = .zero
        let content = NSStackView(views: views); content.orientation = .vertical; content.alignment = .leading; content.spacing = 7; content.detachesHiddenViews = true
        for view in views { view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        let disclosure = ActionButton(title) { if let open { open() } else { content.isHidden.toggle() } }
        disclosure.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil); disclosure.imagePosition = .imageLeading
        disclosure.toolTip = open == nil ? toolText("点击折叠或展开此卡片", "Click to collapse or expand this card") : "打开详细信息"
        disclosure.isBordered = false; disclosure.font = .systemFont(ofSize: 12, weight: .semibold); disclosure.contentTintColor = accent
        let header = NSStackView(views: [disclosure, NSView()]); header.spacing = 5
        if let open {
            let next = ActionButton("查看" + title + "详情", action: open)
            next.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil); next.imagePosition = .imageOnly; next.isBordered = false; next.contentTintColor = accent; next.setAccessibilityLabel(next.title)
            next.widthAnchor.constraint(equalToConstant: 20).isActive = true; header.addArrangedSubview(next)
        }
        let stack = NSStackView(views: [header, content]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8; stack.detachesHiddenViews = true
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        content.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if let container = contentView { pin(stack, to: container, inset: 12) }
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
}

@MainActor
final class CoreUsageView: NSView {
    var cores: [(String, Double)] = [] { didSet { invalidateIntrinsicContentSize(); needsDisplay = true; setAccessibilityValue(cores.map { $0.0 + " " + MetricFormat.percent($0.1) }.joined(separator: ", ")) } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: cores.isEmpty ? 0 : CGFloat(min(32, cores.count)) * 14) }
    override func draw(_ dirtyRect: NSRect) {
        for (index, core) in cores.prefix(32).enumerated() {
            let y = bounds.height - CGFloat(index + 1) * 14
            let area = max(1, bounds.width - 36), count = 28, gap: CGFloat = 2
            let width = max(1, (area - CGFloat(count - 1) * gap) / CGFloat(count))
            for block in 0..<count {
                let active = Double(block) / Double(count) < min(100, max(0, core.1)) / 100
                (active ? (block > 23 ? NSColor.systemRed : .systemCyan) : NSColor.quaternaryLabelColor).setFill()
                NSBezierPath(roundedRect: NSRect(x: CGFloat(block) * (width + gap), y: y + 2, width: width, height: 9), xRadius: 1.5, yRadius: 1.5).fill()
            }
            (String(format: "%.0f%%", core.1) as NSString).draw(at: NSPoint(x: area + 5, y: y), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
        }
    }
}

@MainActor
final class LoadTrendView: NSView {
    var points: [MetricsHistoryPoint] = [] { didSet { needsDisplay = true; updateTooltip() } }
    var minutes: TimeInterval = 5 { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 142) }
    private func updateTooltip() {
        guard let point = points.last else { toolTip = "等待负载采样"; return }
        toolTip = point.date.formatted(date: .omitted, time: .standard) + "\n1 / 5 / 15 分钟负载：" + point.load.map { String(format: "%.2f", $0) }.joined(separator: " / ")
    }
    override func draw(_ dirtyRect: NSRect) {
        let end = Date(), duration = max(1, minutes) * 60, start = end.addingTimeInterval(-duration)
        let values = points.filter { $0.date >= start && $0.date <= end }
        let upper = max(1, ceil((values.flatMap(\.load).max() ?? 1) * 1.1))
        let area = NSRect(x: 22, y: 36, width: max(1, bounds.width - 28), height: max(1, bounds.height - 50))
        for step in 0...3 {
            let y = area.minY + CGFloat(step) / 3 * area.height
            NSColor.separatorColor.withAlphaComponent(0.4).setStroke(); NSBezierPath.strokeLine(from: NSPoint(x: area.minX, y: y), to: NSPoint(x: area.maxX, y: y))
            (String(format: upper < 3 ? "%.1f" : "%.0f", upper * Double(step) / 3) as NSString).draw(at: NSPoint(x: 0, y: y - 5), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
        }
        for index in 0..<3 {
            let path = NSBezierPath(); path.lineWidth = 1.4; var previous: Date?
            for point in values {
                guard point.load.indices.contains(index) else { previous = nil; continue }
                let p = NSPoint(x: area.minX + point.date.timeIntervalSince(start) / duration * area.width, y: area.minY + point.load[index] / upper * area.height)
                if let previous, point.date.timeIntervalSince(previous) < 30 { path.line(to: p) } else { path.move(to: p) }; previous = point.date
            }
            [NSColor.systemRed, .systemCyan, .systemYellow][index].setStroke(); path.stroke()
        }
        let last = values.last?.load.map { String(format: "%.2f", $0) }.joined(separator: " / ") ?? "等待采样"
        ("1m · 5m · 15m    最近 \(Int(minutes)) 分钟" as NSString).draw(at: NSPoint(x: 3, y: 18), withAttributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor])
        (last as NSString).draw(at: NSPoint(x: 3, y: 2), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor])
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
            "filesystems": sample.filesystems.map { disk -> [String: Any] in
                let reserved = disk.usedKiB.flatMap { used in used <= disk.totalKiB - disk.availableKiB ? disk.totalKiB - disk.availableKiB - used : nil }
                return ["mount": disk.mount, "totalKiB": disk.totalKiB, "availableKiB": disk.availableKiB, "usedKiB": disk.usedKiB as Any? ?? NSNull(), "reservedKiB": reserved as Any? ?? NSNull(), "usedPercent": disk.usedPercent]
            }]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "快照不可用"
    }
}
