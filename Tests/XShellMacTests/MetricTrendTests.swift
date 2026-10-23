import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class MetricTrendTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private func point(_ offset: TimeInterval = 0, cpu: Double? = 24, memory: Double? = 61,
                       received: Double? = 1200, sent: Double? = 2400) -> MetricsHistoryPoint {
        .init(date: now.addingTimeInterval(offset), cpu: cpu, memory: memory, received: received, sent: sent)
    }
    private func layout(_ points: [MetricsHistoryPoint], minutes: Double = 5, network: Bool = false,
                        width: CGFloat = 300, interval: TimeInterval = 5) -> MetricTrendLayout {
        .init(points: points, minutes: minutes, network: network, samplingInterval: interval,
              bounds: NSRect(x: 0, y: 0, width: width, height: 156), now: now)
    }
    func testTimeRangesAndPercentageAxisRemainFixed() {
        for minutes in [1.0, 5, 15] {
            let graph = layout([point(-901), point(-20), point(1)], minutes: minutes)
            XCTAssertEqual(graph.end.timeIntervalSince(graph.start), minutes * 60)
            XCTAssertEqual(graph.yValues, [0, 50, 100])
            XCTAssertEqual(graph.points, [point(-20)])
            XCTAssertEqual(graph.x(graph.start), graph.plot.minX)
            XCTAssertEqual(graph.x(graph.end), graph.plot.maxX)
            XCTAssertEqual(graph.y(150), graph.plot.maxY)
            XCTAssertEqual(graph.timeTicks.count, 3)
        }
    }
    func testNetworkUsesVisibleFiniteRatesAndReadableDynamicCeiling() {
        let points = [point(-301, received: 1e12), point(-5, received: 1200, sent: 2000), point(received: .nan, sent: -1)]
        let graph = layout(points, network: true)
        XCTAssertEqual(graph.upper, 2048)
        XCTAssertEqual(graph.yValues, [0, 1024, 2048])
        XCTAssertEqual(layout([point(received: 0, sent: 0)], network: true).upper, 1)
        XCTAssertEqual(MetricTrendLayout.rateTick(0.5), "0.5 B/s")
        for peak in [1.0, 125, 1024, 12000, 1e9, 1e15] {
            XCTAssertGreaterThanOrEqual(MetricTrendLayout.networkUpper(peak), peak)
        }
    }
    func testNarrowTimeTicksStayInsidePlotAndDoNotOverlap() {
        for network in [false, true] {
            for width in [180.0, 256, 300, 456] {
                let graph = layout([point()], network: network, width: width)
                XCTAssertGreaterThan(graph.plot.width, 40)
                XCTAssertGreaterThanOrEqual(graph.timeTicks.count, 1)
                XCTAssertEqual(graph.timeTicks.last, now)
                XCTAssertGreaterThanOrEqual(graph.plot.minX, 30)
                XCTAssertLessThan(graph.plot.maxX, width)
            }
        }
        XCTAssertLessThan(layout([], width: 180).timeTicks.count, 3)
    }
    func testHoverUsesActualSampleWithoutInterpolatingAcrossGaps() {
        let gap = point(-10, cpu: nil, memory: nil, received: nil, sent: nil)
        let graph = layout([point(-30), gap, point(-5)])
        XCTAssertEqual(graph.sample(at: graph.x(now.addingTimeInterval(-4))), point(-5))
        XCTAssertNil(graph.sample(at: graph.x(now.addingTimeInterval(-20))))
        XCTAssertEqual(graph.sample(at: graph.x(gap.date)), gap)
        XCTAssertNil(layout([]).sample(at: 100))
        XCTAssertFalse(graph.connects(now.addingTimeInterval(-60), to: now))
        XCTAssertTrue(layout([], interval: 120).connects(now.addingTimeInterval(-120), to: now))
    }
    func testTooltipShowsExactValuesAndMissingSamples() {
        let chart = MetricTrendView(frame: NSRect(x: 0, y: 0, width: 300, height: 156))
        chart.now = { self.now }
        let cpu = chart.tooltipText(for: point(cpu: nil), cursorDate: now)
        XCTAssertTrue(cpu.contains("CPU  —")); XCTAssertTrue(cpu.contains("61.0%"))
        chart.network = true; chart.interfaceName = "eth0"
        let net = chart.tooltipText(for: point(received: 1024, sent: 2048), cursorDate: now)
        XCTAssertTrue(net.contains("eth0")); XCTAssertTrue(net.contains("1.0 KiB/s")); XCTAssertTrue(net.contains("2.0 KiB/s"))
        let missing = chart.tooltipText(for: nil, cursorDate: now)
        XCTAssertTrue(missing.contains(L10n.text("metric_trend.no_samples")))
        XCTAssertFalse(missing.contains("0 B/s"))
    }
    func testInspectorClearsPreviousInterfaceBeforeNewSessionHasSamples() throws {
        _ = NSApplication.shared
        var session: SSHSession?
        let inspector = ResourceInspectorController { session }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let chart = try XCTUnwrap(descendants(inspector.view).compactMap { $0 as? MetricTrendView }.first { $0.network })
        chart.interfaceName = "previous-interface"
        chart.points = [point()]
        session = try SSHSession(profile: .init(name: "Next", host: "example.invalid", username: "offline"))
        inspector.update()
        XCTAssertNil(chart.interfaceName); XCTAssertTrue(chart.points.isEmpty)
        chart.interfaceName = "previous-interface"
        session = nil; inspector.update()
        XCTAssertNil(chart.interfaceName); XCTAssertTrue(chart.points.isEmpty)
    }
    func testLiveHoverMovesBetweenSamplesWithoutChangingInputFocusAndClearsOnSourceChange() async throws {
        _ = NSApplication.shared
        let tooltip = HoverTooltipController.shared
        let previousPointer = tooltip.pointerLocation, previousEligibility = tooltip.canPresent
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 350, height: 240),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let chart = MetricTrendView(frame: NSRect(x: 15, y: 70, width: 300, height: 156))
        let input = NSTextField(frame: NSRect(x: 15, y: 20, width: 300, height: 26))
        window.contentView?.addSubview(chart); window.contentView?.addSubview(input)
        chart.now = { self.now }; chart.minutes = 1
        chart.points = [point(-30), point(-5, cpu: 42)]
        defer {
            tooltip.dismiss(); tooltip.pointerLocation = previousPointer; tooltip.canPresent = previousEligibility
            window.close()
        }
        tooltip.canPresent = { $0 === window && $0.isVisible }
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(input)
        let responder = window.firstResponder
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance); window.contentView?.layoutSubtreeIfNeeded()
            func hover(_ offset: TimeInterval) {
                let graph = chart.plotLayout
                let point = chart.convert(NSPoint(x: graph.x(now.addingTimeInterval(offset)), y: graph.plot.midY), to: nil)
                tooltip.pointerLocation = { _ in point }; tooltip.updatePointer(in: window)
            }
            hover(-30); try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(tooltip.isVisible); XCTAssertTrue(tooltip.displayedText?.contains("24.0%") == true)
            hover(-5)
            XCTAssertTrue(tooltip.displayedText?.contains("42.0%") == true)
            XCTAssertEqual(chart.hoveredSample?.date, now.addingTimeInterval(-5))
            XCTAssertTrue(window.firstResponder === responder)
            XCTAssertFalse(tooltip.tooltipWindow?.canBecomeKey ?? true)
            if let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                window.contentView?.displayIfNeeded()
                let image = try XCTUnwrap(chart.bitmapImageRepForCachingDisplay(in: chart.bounds))
                chart.cacheDisplay(in: chart.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to:
                    URL(fileURLWithPath: directory).appendingPathComponent("trend-\(appearance.rawValue).png"))
                let bubble = try XCTUnwrap(tooltip.tooltipWindow?.contentView)
                let bubbleImage = try XCTUnwrap(bubble.bitmapImageRepForCachingDisplay(in: bubble.bounds))
                bubble.cacheDisplay(in: bubble.bounds, to: bubbleImage)
                try XCTUnwrap(bubbleImage.representation(using: .png, properties: [:])).write(to:
                    URL(fileURLWithPath: directory).appendingPathComponent("trend-tooltip-\(appearance.rawValue).png"))
            }
            chart.sourceID = UUID().uuidString
            XCTAssertFalse(tooltip.isVisible); XCTAssertNil(chart.hoveredSample)
            hover(-30); try await Task.sleep(for: .milliseconds(80))
            chart.interfaceName = UUID().uuidString
            XCTAssertFalse(tooltip.isVisible); XCTAssertNil(chart.hoveredSample)
            hover(-30); try await Task.sleep(for: .milliseconds(80))
            tooltip.handle(try XCTUnwrap(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, subtype: 0, data1: 0, data2: 0)))
            XCTAssertFalse(tooltip.isVisible); XCTAssertNil(chart.hoveredSample)
        }
    }
}
