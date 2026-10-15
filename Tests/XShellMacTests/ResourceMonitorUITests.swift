import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ResourceMonitorUITests: XCTestCase {
    func testCombinedStatusRetainsKeyMetricsAndDetailsAt420Points() throws {
        _ = NSApplication.shared
        let bar = ResourceMonitorBar()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 70), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        let root = try XCTUnwrap(window.contentView); bar.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: root.leadingAnchor), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor), bar.centerYAnchor.constraint(equalTo: root.centerYAnchor)])
        var state = ResourceMonitorPresentation()
        state.sample = try RemoteMetricsSample.parse(Data("""
        DOCKLARK_METRICS_V1
        host server-01
        cpu 100 0 0 900 0 0 0 0
        btime 1700000000
        MemTotal: 1000 kB
        MemAvailable: 878 kB
        SwapTotal: 1000 kB
        SwapFree: 978 kB
        load 0.13 0.05 0.01
        uptime 129600
        cores 8
        DOCKLARK_METRICS_END
        """.utf8))
        state.cpuPercent = 0.3; state.updatedAt = Date(); state.message = "采集正常"
        let endpoint = "root@very-long-production-hostname.example.test:2222"
        bar.update(state, endpoint: endpoint)
        bar.updateConnection(endpoint: endpoint, status: "SSH 已连接；当前资产以终端为准", state: .connected, dimensions: "142×34")
        window.makeKeyAndOrderFront(nil)
        for width in [CGFloat(420), 1180] {
            window.setContentSize(NSSize(width: width, height: 70))
            for theme in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: theme); root.layoutSubtreeIfNeeded()
                XCTAssertEqual(bar.frame.height, 30, accuracy: 0.1); XCTAssertFalse(bar.hasAmbiguousLayout)
                for field in [bar.cpuField, bar.memoryField] {
                    let frame = field.convert(field.bounds, to: bar)
                    XCTAssertGreaterThan(frame.width, 35); XCTAssertLessThanOrEqual(frame.maxX, bar.detailsButton.frame.minX)
                }
                XCTAssertGreaterThan(bar.connectionField.frame.width, 15)
                XCTAssertLessThanOrEqual(bar.settingsButton.frame.maxX, bar.bounds.maxX)
                if let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] {
                    let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds)); root.cacheDisplay(in: root.bounds, to: bitmap)
                    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("status-\(Int(width))-\(theme == .aqua ? "light" : "dark").png"))
                }
            }
        }
        XCTAssertTrue(bar.detailsText.contains(endpoint)); XCTAssertTrue(bar.detailsText.contains("142×34"))
        XCTAssertTrue(bar.detailsText.contains("Swap")); XCTAssertTrue(bar.detailsText.contains("server-01"))
        state.isStale = true; state.message = "响应超时"; bar.update(state, endpoint: endpoint)
        XCTAssertTrue(bar.cpuField.stringValue.hasSuffix("*")); XCTAssertTrue(bar.detailsText.contains(L10n.text("resource_monitor_bar.nresource_data_is_stale")))
    }
    func testMonitorFitsBothThemesAndNarrowPaneWithoutWrapping() async throws {
        _ = NSApplication.shared
        let suite = "Docklark.Monitor.UI.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ResourceMonitorPreferences(defaults: defaults)
        let bar = ResourceMonitorBar(preferences: settings)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        bar.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(bar)
        NSLayoutConstraint.activate([bar.topAnchor.constraint(equalTo: root.topAnchor),
                                     bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                                     bar.trailingAnchor.constraint(equalTo: root.trailingAnchor)])
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: theme); window.makeKeyAndOrderFront(nil)
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(bar.frame.height, 30, accuracy: 0.1)
            XCTAssertFalse(bar.hasAmbiguousLayout)
            XCTAssertGreaterThan(bar.metrics.frame.width, 200)
            XCTAssertLessThanOrEqual(bar.settingsButton.frame.maxX, bar.bounds.maxX)
            XCTAssertNotNil(bar.layer?.backgroundColor)
        }
        XCTAssertTrue(settings.setInterval(17)); XCTAssertTrue(bar.settingsButton.title.contains(L10n.language == .english ? "17s" : "17秒"))
        settings.setEnabled(false); XCTAssertTrue(bar.settingsButton.title.contains(L10n.language == .english ? "Paused" : "已暂停"))
    }
    func testComposerRemainsOneRowWithMultilineContent() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false)
        defer { workspace.window?.close() }
        let profile = ConnectionProfile(name: "离线测试", host: "example.test", username: "ops", authentication: .interactive)
        workspace.open(profile, startImmediately: false)
        workspace.showWindow(nil); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        let scroll = try XCTUnwrap(pane.composer.enclosingScrollView)
        XCTAssertEqual(scroll.frame.height, 26, accuracy: 0.1)
        pane.composer.string = Array(repeating: "echo test", count: 100).joined(separator: "\n")
        pane.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.frame.height, 26, accuracy: 0.1)
        XCTAssertTrue(pane.composer.string.contains("\n")); XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertNil(pane.resourceMonitor.presentation.sample)
        XCTAssertFalse(pane.resourceMonitor.isCollecting)
    }
    func testCompactComposerReturnStillSubmitsOnlyOnce() async throws {
        _ = NSApplication.shared
        let composer = CommandComposerView(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        var submissions = 0; composer.onSubmit = { submissions += 1 }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        composer.keyDown(with: event); XCTAssertEqual(submissions, 1)
    }
}
