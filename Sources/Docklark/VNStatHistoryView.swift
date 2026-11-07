import AppKit
import SessionCore

@MainActor
final class VNStatHistoryView: NSView {
    private let snapshots: [VNStatInterface]
    private let interface = NSPopUpButton()
    private let period = NSSegmentedControl(labels: ["5 分钟", "小时", "天", "月", "年"], trackingMode: .selectOne, target: nil, action: nil)
    private let values = NSTextField(wrappingLabelWithString: "")
    private let chart = TrafficBarsView()
    init(_ snapshots: [VNStatInterface]) {
        self.snapshots = snapshots; super.init(frame: .zero)
        interface.addItems(withTitles: snapshots.map(\.name)); interface.target = self; interface.action = #selector(update)
        period.selectedSegment = 2; period.target = self; period.action = #selector(update)
        values.font = .systemFont(ofSize: 11); values.isSelectable = true
        let note = NSTextField(wrappingLabelWithString: "读取远端已有 vnStat 数据库；柱形图最多展示最近 24 条记录。橙色为上传，青色为下载。")
        note.font = .systemFont(ofSize: 10); note.textColor = .secondaryLabelColor
        let root = NSStackView(views: [interface, period, values, chart, note]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 10
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }; pin(root, to: self); update()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    @objc private func update() {
        guard snapshots.indices.contains(interface.indexOfSelectedItem) else { return }
        let snapshot = snapshots[interface.indexOfSelectedItem], key = ["fiveminute", "hour", "day", "month", "year"][period.selectedSegment]
        let points = (snapshot.periods[key] ?? []).sorted { $0.label < $1.label }; chart.points = Array(points.suffix(24))
        values.stringValue = "累计上传 " + (snapshot.sent.map(MetricFormat.bytes) ?? "未提供") + " · 下载 " + (snapshot.received.map(MetricFormat.bytes) ?? "未提供") + (points.isEmpty ? "\n此周期尚无数据。" : "\n\(points.count) 条已存记录")
    }
}

@MainActor
private final class TrafficBarsView: NSView {
    var points: [VNStatPoint] = [] { didSet { needsDisplay = true; toolTip = points.map { $0.label + " ↑ " + MetricFormat.bytes($0.sent) + " ↓ " + MetricFormat.bytes($0.received) }.joined(separator: "\n") } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 185) }
    override func draw(_ dirtyRect: NSRect) {
        let area = bounds.insetBy(dx: 8, dy: 25), maximum = max(1, points.map { max($0.sent, $0.received) }.max() ?? 1)
        NSColor.separatorColor.setStroke(); NSBezierPath.strokeLine(from: NSPoint(x: area.minX, y: area.minY), to: NSPoint(x: area.maxX, y: area.minY))
        guard !points.isEmpty else { return }
        let group = area.width / CGFloat(points.count), width = max(1, group / 3)
        for (i, point) in points.enumerated() {
            for (j, value) in [point.sent, point.received].enumerated() {
                (j == 0 ? NSColor.systemOrange : .systemCyan).setFill()
                NSBezierPath(rect: NSRect(x: area.minX + CGFloat(i) * group + CGFloat(j) * width, y: area.minY, width: width, height: CGFloat(Double(value) / Double(maximum)) * area.height)).fill()
            }
        }
        ((points.first?.label ?? "") + " → " + (points.last?.label ?? "") as NSString).draw(at: NSPoint(x: 8, y: 3), withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor])
    }
}
