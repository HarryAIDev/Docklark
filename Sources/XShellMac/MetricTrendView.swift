import AppKit
import SessionCore

/// One geometry snapshot is shared by drawing, ticks and pointer hit testing.
struct MetricTrendLayout {
    let points: [MetricsHistoryPoint]
    let start: Date
    let end: Date
    let plot: NSRect
    let upper: Double
    let network: Bool
    let samplingInterval: TimeInterval
    let timeTicks: [Date]
    var yValues: [Double] { [0, upper / 2, upper] }

    init(points: [MetricsHistoryPoint], minutes: Double, network: Bool, samplingInterval: TimeInterval,
         bounds: NSRect, now: Date) {
        self.end = now
        let start = now.addingTimeInterval(-max(1, minutes) * 60)
        self.start = start
        self.network = network
        self.samplingInterval = max(1, samplingInterval)
        self.points = points.filter { $0.date >= start && $0.date <= now }
        let peak = self.points.flatMap { [$0.received, $0.sent].compactMap { Self.valid($0) } }.max() ?? 0
        self.upper = network ? Self.networkUpper(peak) : 100
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        let labels = [0.0, upper / 2, upper].map { network ? Self.rateTick($0) : String(format: "%.0f%%", $0) }
        let labelWidth = labels.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 30
        let left = ceil(labelWidth) + 14
        self.plot = NSRect(x: bounds.minX + left, y: bounds.minY + 38,
                           width: max(1, bounds.width - left - 12), height: max(1, bounds.height - 50))
        let timeWidth = ("00:00:00" as NSString).size(withAttributes: [.font: font]).width
        self.timeTicks = plot.width >= timeWidth * 3 + 20 ? [start, start.addingTimeInterval(now.timeIntervalSince(start) / 2), now]
            : plot.width >= timeWidth * 2 + 8 ? [start, now] : [now]
    }
    static func valid(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }
    static func networkUpper(_ peak: Double) -> Double {
        guard peak.isFinite, peak > 1 else { return 1 }
        let unit = pow(1024, min(4, floor(log(peak) / log(1024))))
        let scaled = peak / unit
        let magnitude = pow(10, floor(log10(scaled)))
        let fraction = scaled / magnitude
        let rounded = [1.0, 2, 5, 10].first { $0 >= fraction } ?? 10
        return rounded * magnitude * unit
    }
    static func rateTick(_ value: Double) -> String {
        value > 0 && value < 1 ? String(format: "%.1f B/s", value) : MetricFormat.rate(value)
    }
    func values(_ point: MetricsHistoryPoint) -> [Double?] {
        (network ? [point.received, point.sent] : [point.cpu, point.memory]).map { Self.valid($0) }
    }
    func x(_ date: Date) -> CGFloat { plot.minX + date.timeIntervalSince(start) / end.timeIntervalSince(start) * plot.width }
    func y(_ value: Double) -> CGFloat { plot.minY + min(1, max(0, value / upper)) * plot.height }
    func date(at x: CGFloat) -> Date {
        start.addingTimeInterval(min(1, max(0, (x - plot.minX) / plot.width)) * end.timeIntervalSince(start))
    }
    func sample(at x: CGFloat) -> MetricsHistoryPoint? {
        let date = date(at: x)
        guard let point = points.min(by: { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }),
              abs(point.date.timeIntervalSince(date)) <= max(1, samplingInterval * 0.6) else { return nil }
        return point
    }
    func connects(_ earlier: Date, to later: Date) -> Bool {
        later >= earlier && later.timeIntervalSince(earlier) <= samplingInterval * 2 + 8
    }
}

@MainActor
final class MetricTrendView: NSView, HoverTooltipTarget {
    var points: [MetricsHistoryPoint] = [] { didSet { if points != oldValue { invalidatePlot() } } }
    var minutes: Double = 5 { didSet { if minutes != oldValue { clearHover(); invalidatePlot() } } }
    var network = false { didSet { clearHover(); invalidatePlot() } }
    var samplingInterval: TimeInterval = 5 { didSet { if samplingInterval != oldValue { invalidatePlot() } } }
    var sourceID: String? { didSet { if sourceID != oldValue { clearHover() } } }
    var interfaceName: String? { didSet { if interfaceName != oldValue { clearHover() } } }
    var now: () -> Date = Date.init
    private var renderedLayout: MetricTrendLayout?
    private var hoverLocation: NSPoint?
    private(set) var hoveredSample: MetricsHistoryPoint?
    lazy var tooltipFeedback: HoverTooltipFeedback = {
        let feedback = HoverTooltipFeedback(self)
        feedback.delay = 0
        feedback.textProvider = { [weak self] in self?.hoverText() }
        feedback.anchorProvider = { [weak self] in
            self?.hoverLocation.map { NSRect(x: $0.x + 8, y: $0.y, width: 1, height: 12) }
        }
        feedback.onDismiss = { [weak self] in self?.resetHover() }
        return feedback
    }()
    private let axisFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private lazy var timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    private var heightConstraint: NSLayoutConstraint?
    var preferredHeight: CGFloat = 156 { didSet { heightConstraint?.constant = preferredHeight } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        heightConstraint = heightAnchor.constraint(equalToConstant: preferredHeight)
        heightConstraint?.isActive = true
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    var plotLayout: MetricTrendLayout {
        if let renderedLayout { return renderedLayout }
        let value = MetricTrendLayout(points: points, minutes: minutes, network: network,
                                      samplingInterval: samplingInterval, bounds: bounds, now: now())
        renderedLayout = value
        return value
    }
    private func invalidatePlot() {
        renderedLayout = nil
        needsDisplay = true
        if hoverLocation != nil { HoverTooltipController.shared.updatePointer(in: window) }
    }
    func clearHover() { resetHover(); HoverTooltipController.shared.dismiss(in: self) }
    private func resetHover() { hoverLocation = nil; hoveredSample = nil; needsDisplay = true }
    private func hoverText() -> String? {
        guard let window else { return nil }
        let location = convert(HoverTooltipController.shared.pointerLocation(window), from: nil)
        let layout = plotLayout
        guard layout.plot.contains(location) else { resetHover(); return nil }
        hoverLocation = location
        hoveredSample = layout.sample(at: location.x)
        needsDisplay = true
        return tooltipText(for: hoveredSample, cursorDate: layout.date(at: location.x))
    }
    func tooltipText(for point: MetricsHistoryPoint?, cursorDate: Date) -> String {
        let time = timeFormatter.string(from: point?.date ?? cursorDate)
        let values = point.map { plotLayout.values($0) } ?? [nil, nil]
        let heading = time + (network ? " · " + (interfaceName ?? "—") : "")
        guard values.contains(where: { $0 != nil }) else { return heading + "\n" + L10n.text("metric_trend.no_samples") }
        if network {
            return heading + "\n↓ " + L10n.text("metric_trend.receive") + "  " + MetricFormat.rate(values[0])
                + "\n↑ " + L10n.text("metric_trend.send") + "  " + MetricFormat.rate(values[1])
        }
        return heading + "\nCPU  " + MetricFormat.percent(values[0])
            + "\n" + L10n.text("metric_trend.memory") + "  " + MetricFormat.percent(values[1])
    }
    override func accessibilityLabel() -> String? {
        (network ? "RX / TX" : L10n.text("metric_trend.cpu_memory"))
            + toolText("，最近 ", ", last ") + String(Int(minutes)) + toolText(" 分钟", " minutes")
    }
    override func updateTrackingAreas() { super.updateTrackingAreas(); tooltipFeedback.updateTracking() }
    override func viewWillMove(toWindow newWindow: NSWindow?) { clearHover(); super.viewWillMove(toWindow: newWindow) }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tooltipFeedback.updateTracking() }
    override func viewDidHide() { super.viewDidHide(); clearHover() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); clearHover(); needsDisplay = true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        clearHover(); renderedLayout = nil; needsDisplay = true
    }
    override func scrollWheel(with event: NSEvent) { clearHover(); super.scrollWheel(with: event) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        let layout = plotLayout
        let attributes: [NSAttributedString.Key: Any] = [.font: axisFont, .foregroundColor: NSColor.secondaryLabelColor]
        for value in layout.yValues {
            let y = layout.y(value)
            let line = NSBezierPath()
            line.move(to: NSPoint(x: layout.plot.minX, y: y)); line.line(to: NSPoint(x: layout.plot.maxX, y: y))
            NSColor.separatorColor.setStroke(); line.lineWidth = 0.5; line.stroke()
            let text = (network ? MetricTrendLayout.rateTick(value) : String(format: "%.0f%%", value)) as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: layout.plot.minX - size.width - 6, y: y - size.height / 2), withAttributes: attributes)
        }
        for (index, date) in layout.timeTicks.enumerated() {
            let text = timeFormatter.string(from: date) as NSString, size = text.size(withAttributes: attributes)
            let x = index == layout.timeTicks.count - 1 ? layout.x(date) - size.width
                : index == 0 ? layout.x(date) : layout.x(date) - size.width / 2
            text.draw(at: NSPoint(x: x, y: bounds.minY + 21), withAttributes: attributes)
        }
        NSGraphicsContext.saveGraphicsState()
        layout.plot.insetBy(dx: -1, dy: -1).clip()
        for series in 0..<2 {
            let path = NSBezierPath()
            var previous: Date?
            for point in layout.points {
                guard let value = layout.values(point)[series] else { previous = nil; continue }
                let location = NSPoint(x: layout.x(point.date), y: layout.y(value))
                if let previous, layout.connects(previous, to: point.date) { path.line(to: location) }
                else { path.move(to: location) }
                previous = point.date
            }
            if series == 1 { path.setLineDash([4, 3], count: 2, phase: 0) }
            (series == 0 ? NSColor.systemBlue : NSColor.systemOrange).setStroke()
            path.lineWidth = 1.5; path.stroke()
        }
        if let hoverLocation {
            let x = hoveredSample.map { layout.x($0.date) } ?? hoverLocation.x
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x, y: layout.plot.minY)); line.line(to: NSPoint(x: x, y: layout.plot.maxY))
            line.setLineDash([2, 2], count: 2, phase: 0)
            NSColor.secondaryLabelColor.setStroke(); line.lineWidth = 1; line.stroke()
            if let point = hoveredSample {
                for (index, value) in layout.values(point).enumerated() {
                    guard let value else { continue }
                    (index == 0 ? NSColor.systemBlue : NSColor.systemOrange).setFill()
                    NSBezierPath(ovalIn: NSRect(x: x - 3, y: layout.y(value) - 3, width: 6, height: 6)).fill()
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        var legendX = layout.plot.minX
        for (index, title) in (network ? ["↓ RX", "↑ TX"] : ["CPU", L10n.text("metric_trend.memory")]).enumerated() {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: legendX, y: bounds.minY + 10)); line.line(to: NSPoint(x: legendX + 15, y: bounds.minY + 10))
            if index == 1 { line.setLineDash([4, 3], count: 2, phase: 0) }
            (index == 0 ? NSColor.systemBlue : NSColor.systemOrange).setStroke(); line.lineWidth = 1.5; line.stroke()
            (title as NSString).draw(at: NSPoint(x: legendX + 20, y: bounds.minY + 3), withAttributes: attributes)
            legendX += 36 + (title as NSString).size(withAttributes: attributes).width
        }
    }
}
