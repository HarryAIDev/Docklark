import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ResourceMonitorUITests: XCTestCase {
    func testAdaptiveMetricsRevealSecondaryFieldsAndFitMinimumPane() async throws {
        _ = NSApplication.shared
        let bar = ResourceMonitorBar()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        let root = try XCTUnwrap(window.contentView); bar.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: root.leadingAnchor), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor), bar.centerYAnchor.constraint(equalTo: root.centerYAnchor)])
        bar.updateConnection(endpoint: "operator@very-long-production-host.example.test:2222", status: "SSH 已连接", state: .connected, dimensions: "120×40")
        bar.cpuField.stringValue = "CPU 98.5%"; bar.memoryField.stringValue = "内存 78.2%"
        bar.swapField.stringValue = "Swap 25.3%"; bar.loadField.stringValue = "负载 12.34 / 8.90 / 7.65"; bar.uptimeField.stringValue = "运行 416天 1小时"
        window.makeKeyAndOrderFront(nil)
        for width in [1280.0, 850, 420, 260] {
            window.setContentSize(NSSize(width: width, height: 50)); root.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80)); root.layoutSubtreeIfNeeded()
            for button in [bar.detailsButton, bar.settingsButton] {
                XCTAssertGreaterThanOrEqual(button.frame.minX, 0)
                XCTAssertLessThanOrEqual(button.frame.maxX, width, "root=\(root.frame), bar=\(bar.frame), minimum=\(window.contentMinSize)")
            }
            XCTAssertGreaterThanOrEqual(bar.connectionField.frame.width, 31)
            if width == 1280 {
                for field in [bar.swapField, bar.loadField, bar.uptimeField] { XCTAssertFalse(field.isHidden) }
            }
            if width >= 420 { XCTAssertFalse(bar.cpuField.isHidden); XCTAssertFalse(bar.memoryField.isHidden) }
            for field in [bar.stateField, bar.connectionField, bar.cpuField, bar.memoryField, bar.swapField, bar.loadField, bar.uptimeField] where !field.isHidden {
                let frame = field.convert(field.bounds, to: bar)
                XCTAssertLessThanOrEqual(frame.maxX, bar.detailsButton.frame.minX)
            }
        }
    }
    func testDetailsContainCapacitiesWithoutNestedTooltipsAndFitBothThemes() async throws {
        _ = NSApplication.shared
        let suite = "Docklark.Details.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ResourceMonitorPreferences(defaults: defaults)
        let bar = ResourceMonitorBar(preferences: preferences)
        bar.detailsPopover.animates = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 430), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { bar.detailsPopover.close(); window.close() }
        let root = try XCTUnwrap(window.contentView)
        bar.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: root.leadingAnchor), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor), bar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -15)])
        var state = ResourceMonitorPresentation()
        let sample = """
        DOCKLARK_METRICS_V1
        host server-01
        cpu 100 0 0 900 0 0 0 0
        btime 1700000000
        MemTotal: 41125151 kB
        MemAvailable: 36280443 kB
        SwapTotal: 41869640 kB
        SwapFree: 40949269 kB
        load 0.13 0.05 0.01
        uptime 129600
        cores 8
        DOCKLARK_METRICS_END
        """
        state.sample = try RemoteMetricsSample.parse(Data(sample.utf8))
        state.cpuPercent = 0.3; state.updatedAt = Date(timeIntervalSince1970: 1_790_000_000)
        state.message = L10n.text("resource_monitor_bar.connected")
        bar.update(state, endpoint: "root @ 192.0.2.49 : 22")
        bar.updateConnection(endpoint: "root @ 192.0.2.49 : 22", status: state.message, state: .connected, dimensions: "142×35")
        XCTAssertTrue(bar.detailsText.contains("11.8%")); XCTAssertTrue(bar.detailsText.contains("2.2%"))
        XCTAssertTrue(bar.detailsText.contains("4.62 GB")); XCTAssertTrue(bar.detailsText.contains("39.22 GB"))
        XCTAssertTrue(bar.detailsText.contains("898.8 MB")); XCTAssertTrue(bar.detailsText.contains("39.93 GB"))
        XCTAssertNil(bar.detailsField.toolTip)
        XCTAssertEqual(bar.detailsButton.toolTip, L10n.text("resource_monitor_bar.connection_and_resource_details"))
        XCTAssertFalse(bar.detailsText.contains("sudo")); XCTAssertFalse(bar.detailsText.contains("堡垒机菜单"))
        XCTAssertEqual(bar.accessibilityLabel(), bar.detailsText)
        window.makeKeyAndOrderFront(nil)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: theme); bar.detailsPopover.appearance = window.appearance
            root.layoutSubtreeIfNeeded()
            bar.detailsButton.performClick(nil)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(bar.detailsPopover.isShown)
            let content = try XCTUnwrap(bar.detailsField.window?.contentView)
            content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
            XCTAssertFalse(bar.detailsField.hasAmbiguousLayout)
            XCTAssertLessThanOrEqual(bar.detailsField.frame.maxY, bar.detailsField.superview!.bounds.height)
            if let path = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] {
                let directory = URL(fileURLWithPath: path); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let name = "details-\(L10n.language.rawValue)-\(theme == .aqua ? "light" : "dark").png"
                // NSPopover uses compositor-backed vibrancy: cacheDisplay can return
                // an empty bitmap. Capture only this disposable test popover window.
                let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-a", "-l", String(try XCTUnwrap(content.window).windowNumber), directory.appendingPathComponent(name).path]
                try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
            }
            bar.detailsPopover.close()
        }
        state.sample = try RemoteMetricsSample.parse(Data(sample.replacingOccurrences(of: "MemAvailable: 36280443", with: "MemFree: 36280443")
            .replacingOccurrences(of: "SwapTotal: 41869640", with: "SwapTotal: 0").replacingOccurrences(of: "SwapFree: 40949269", with: "SwapFree: 0").utf8))
        state.isStale = true; bar.update(state, endpoint: "server-01")
        XCTAssertTrue(bar.detailsText.contains("≈")); XCTAssertTrue(bar.detailsText.contains(L10n.text("resource_monitor_bar.disabled")))
        XCTAssertTrue(bar.detailsText.contains(L10n.text("resource_monitor_bar.nresource_data_is_stale")))
        preferences.setEnabled(false); XCTAssertTrue(bar.detailsText.contains("4.62 GB"))
        bar.update(ResourceMonitorPresentation(), endpoint: nil)
        XCTAssertFalse(bar.detailsText.contains("4.62 GB")); XCTAssertTrue(bar.detailsText.contains("Swap —"))
    }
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
