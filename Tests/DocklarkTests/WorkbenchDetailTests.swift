import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class WorkbenchDetailTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func assertCardColor(_ card: ResourceMetricCard, appearance: NSAppearance, file: StaticString = #filePath, line: UInt = #line) throws {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance { resolved = card.fillColor.usingColorSpace(.sRGB) }
        let color = try XCTUnwrap(resolved, file: file, line: line)
        let brightness = (color.redComponent + color.greenComponent + color.blueComponent) / 3
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua {
            XCTAssertGreaterThan(brightness, 0.8, "浅色卡片不应沿用创建时的深色背景", file: file, line: line)
        } else {
            XCTAssertLessThan(brightness, 0.4, "深色卡片不应沿用创建时的浅色背景", file: file, line: line)
        }
    }
    private func assertCardsRender(in root: NSView, theme: NSAppearance.Name, file: StaticString = #filePath, line: UInt = #line) throws {
        root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
        let cards = descendants(root).compactMap { $0 as? ResourceMetricCard }
        XCTAssertFalse(cards.isEmpty, file: file, line: line)
        for card in cards {
            XCTAssertEqual(card.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), theme, file: file, line: line)
            try assertCardColor(card, appearance: card.effectiveAppearance, file: file, line: line)
            let bitmap = try XCTUnwrap(card.bitmapImageRepForCachingDisplay(in: card.bounds), file: file, line: line)
            card.cacheDisplay(in: card.bounds, to: bitmap)
            // The middle of the left padding contains only the card surface.
            let x = Int(6 * CGFloat(bitmap.pixelsWide) / card.bounds.width)
            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB), file: file, line: line)
            let brightness = (color.redComponent + color.greenComponent + color.blueComponent) / 3
            if theme == .aqua { XCTAssertGreaterThan(brightness, 0.8, file: file, line: line) }
            else { XCTAssertLessThan(brightness, 0.4, file: file, line: line) }
        }
    }
    func testMetricCardResolvesAppearanceAtDrawTimeInsteadOfCreation() throws {
        _ = NSApplication.shared
        for creationTheme in [NSAppearance.Name.aqua, .darkAqua] {
            var card: ResourceMetricCard?
            try XCTUnwrap(NSAppearance(named: creationTheme)).performAsCurrentDrawingAppearance {
                card = ResourceMetricCard("存储", symbol: "internaldrive", views: [])
            }
            for theme in [NSAppearance.Name.aqua, .darkAqua] {
                try assertCardColor(XCTUnwrap(card), appearance: XCTUnwrap(NSAppearance(named: theme)))
            }
        }
    }
    private func sample(_ tick: Int, includeFilesystems: Bool = true) -> Data {
        let value = """
        DOCKLARK_METRICS_V1
        host fixture-host
        cpu \(100 + tick * 30) 0 20 \(900 + tick * 70) 0 0 0 0
        btime 1700000000
        MemTotal: 8000000 kB
        MemAvailable: 5000000 kB
        MemFree: 1000000 kB
        Cached: 3000000 kB
        Buffers: 100000 kB
        SwapTotal: 1000000 kB
        SwapFree: 950000 kB
        load 0.2 0.4 0.5
        uptime \(100 + tick * 5)
        cores 2
        DOCKLARK_METRICS_END
        DOCKLARK_EXT_V1
        system\tUbuntu Fixture LTS
        cpumodel\tFixture CPU
        net\teth0\t\(10000 + tick * 500)\t\(5000 + tick * 200)\t
        route\teth0
        addr\teth0\t192.0.2.1/24
        core\tcpu0\t\(100 + tick * 30)\t0\t20\t\(900 + tick * 70)\t0\t0\t0\t0
        core\tcpu1\t\(100 + tick * 30)\t0\t20\t\(900 + tick * 70)\t0\t0\t0\t0
        fs\t/dev/sda1\t10000000\t5000000\t44\t10\t/
        fsused\t/\t4000000
        fstype\t/\text4
        block\tsda1\t\(10000 + tick * 100)\t\(20000 + tick * 100)\t\(20 + tick)\t\(30 + tick)\t\(10 + tick)\t\(20 + tick)
        DOCKLARK_EXT_END
        """
        return Data(value.components(separatedBy: .newlines).filter { includeFilesystems || !$0.hasPrefix("fs") }.joined(separator: "\n").utf8)
    }
    func testModelCheckboxSelectionAndPerModelCapacity() throws {
        let view = AIModelSelectionView(frame: .zero)
        view.configure(["gpt-6.1-terra", "gpt-4.1-mini", "text-embedding-3-small"], selected: ["gpt-6.1-terra"], windows: [:], detected: [:])
        let table = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(table.numberOfRows, 2)
        let row = try XCTUnwrap(view.catalog.firstIndex(of: "gpt-4.1-mini"))
        let box = try XCTUnwrap(view.tableView(table, viewFor: table.tableColumns[0], row: row) as? NSButton)
        box.performClick(nil); XCTAssertEqual(view.selected, ["gpt-6.1-terra", "gpt-4.1-mini"])
        let capacity = try XCTUnwrap(view.tableView(table, viewFor: table.tableColumns[2], row: row) as? NSTextField)
        capacity.stringValue = "262144"; view.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: capacity))
        XCTAssertEqual(view.windows["gpt-4.1-mini"], 262144)
        capacity.stringValue = ""; view.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: capacity))
        XCTAssertNil(view.windows["gpt-4.1-mini"])
    }
    func testLegacyTrafficHistoryDisplaysNewestRecordsChronologically() throws {
        let days = (1...30).reversed().map { ["date": ["year": 2026, "month": 11, "day": $0], "rx": $0, "tx": $0] as [String: Any] }
        let data = try JSONSerialization.data(withJSONObject: ["vnstatversion": "1.17", "interfaces": [["id": "eth0", "traffic": ["days": days]]]])
        let view = VNStatHistoryView(try VNStatInterface.parse(data))
        let chart = try XCTUnwrap(descendants(view).first { $0.toolTip?.contains("2026-11-") == true })
        let lines = try XCTUnwrap(chart.toolTip).components(separatedBy: .newlines)
        XCTAssertEqual(lines.count, 24); XCTAssertTrue(lines.first?.hasPrefix("2026-11-07") == true); XCTAssertTrue(lines.last?.hasPrefix("2026-11-30") == true)
    }
    func testStorageUsesExactUsedBytesAndDirectionalIO() throws {
        let before = try RemoteMetricsSample.parse(sample(0)), after = try RemoteMetricsSample.parse(sample(1))
        let disk = try XCTUnwrap(after.filesystems.first)
        XCTAssertEqual(disk.usedKiB, 4_000_000)
        XCTAssertNotEqual(disk.usedKiB, disk.totalKiB - disk.availableKiB)
        let view = StorageOverviewView(disk, presentation: ResourceMonitorPresentation())
        XCTAssertEqual(try XCTUnwrap(descendants(view).compactMap { $0 as? NSProgressIndicator }.first).doubleValue, 40)
        let activity = try XCTUnwrap(after.diskActivity(since: before)["sda1"])
        XCTAssertEqual(activity.readOperationsPerSecond, 0.2)
        XCTAssertEqual(activity.writeOperationsPerSecond, 0.2)
        XCTAssertEqual(activity.readLatencyMilliseconds, 1)
        XCTAssertEqual(activity.writeLatencyMilliseconds, 1)
        XCTAssertEqual(after.systemName, "Ubuntu Fixture LTS"); XCTAssertEqual(after.cpuModel, "Fixture CPU")
    }
    func testDashboardAndBoundDetailWindowsRenderInBothThemes() async throws {
        let f = try TerminalFixture(); addTeardownBlock { await f.cleanup() }
        let previousAppearance = NSApp.appearance
        defer { NSApp.appearance = previousAppearance }
        try await f.local(); let port = try f.startServer(); try await Task.sleep(for: .milliseconds(150)); f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        var requests: [ResourceMonitor.Completion] = []
        let filesystemSample = sample(0)
        let service = SessionMonitoringService(schedulesAutomatically: false, makeMonitor: { ResourceMonitor(schedulesAutomatically: false) { _, done in requests.append(done); return {} } }, diskRunner: { _, done in done(.success(filesystemSample)); return {} })
        service.register(f.session); service.monitor(for: f.session).refreshNow(); try XCTUnwrap(requests.last)(.success(sample(0, includeFilesystems: false)))
        service.monitor(for: f.session).refreshNow(); try XCTUnwrap(requests.last)(.success(sample(1, includeFilesystems: false)))
        let processes = ProcessSnapshotService(schedulesAutomatically: false) { _, done in
            done(.success(Data("201\t1000\troot\t2.3\t2048\t/usr/sbin/sshd -D\n202\t1001\tdemo\t3.5\t4096\t/usr/sbin/nginx -g daemon off\n".utf8))); return {}
        }
        var tick = 2
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: theme)
            let opposite = try XCTUnwrap(NSAppearance(named: theme == .aqua ? .darkAqua : .aqua))
            var inspector: ResourceInspectorController!
            // Simulate callbacks whose drawing context still uses the system theme.
            opposite.performAsCurrentDrawingAppearance {
                inspector = ResourceInspectorController(sessionProvider: { f.session }, processes: processes, monitoring: service)
            }
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 340, height: 920), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentViewController = inspector; window.setContentSize(NSSize(width: 340, height: 920)); window.title = "Docklark 状态看板验收"
            defer { window.close() }
            window.makeKeyAndOrderFront(nil); inspector.update()
            try await Task.sleep(for: .milliseconds(80))
            try assertCardsRender(in: inspector.view, theme: theme)
            XCTAssertFalse(inspector.view.hasAmbiguousLayout)
            XCTAssertTrue(descendants(inspector.view).contains { $0 is MemoryOverviewView })
            if let processTable = descendants(inspector.view).compactMap({ $0 as? NSTableView }).first(where: { $0.identifier?.rawValue == "Docklark.Resources.TopProcesses" }) {
                XCTAssertLessThanOrEqual(processTable.rect(ofColumn: 4).maxX, processTable.enclosingScrollView!.contentSize.width + 1, "窄看板应直接显示内存列")
            }
            try capture(window, name: "dashboard-\(theme == .aqua ? "light" : "dark").png")
            for section in [ResourceDetailSection.network, .storage, .processes, .cpu, .memory] {
                var controller: ResourceDetailController!
                opposite.performAsCurrentDrawingAppearance {
                    controller = ResourceDetailController(section: section, session: f.session, monitoring: service, processes: processes)
                }
                defer { controller.close() }
                controller.showWindow(nil); controller.refresh(); let root = try XCTUnwrap(controller.window?.contentView); root.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(70)); XCTAssertFalse(root.hasAmbiguousLayout)
                if section == .network || section == .storage { try assertCardsRender(in: root, theme: theme) }
                if section == .storage {
                    let oldCard = try XCTUnwrap(descendants(root).compactMap { $0 as? ResourceMetricCard }.first)
                    service.monitor(for: f.session).refreshNow()
                    let completion = try XCTUnwrap(requests.last)
                    opposite.performAsCurrentDrawingAppearance { completion(.success(sample(tick, includeFilesystems: false))); controller.refresh() }
                    tick += 1
                    try await Task.sleep(for: .milliseconds(70))
                    XCTAssertFalse(oldCard === descendants(root).compactMap { $0 as? ResourceMetricCard }.first)
                    try assertCardsRender(in: root, theme: theme)
                    for changedTheme in [NSAppearance.Name.aqua, .darkAqua, theme] {
                        NSApp.appearance = NSAppearance(named: changedTheme)
                        try await Task.sleep(for: .milliseconds(70))
                        try assertCardsRender(in: root, theme: changedTheme)
                    }
                }
                if section == .processes {
                    let search = try XCTUnwrap(descendants(root).compactMap { $0 as? NSSearchField }.first)
                    search.stringValue = "nginx"; controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
                    let table = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTableView }.first); XCTAssertEqual(table.numberOfRows, 1)
                }
                try capture(try XCTUnwrap(controller.window), name: "details-\(section)-\(theme == .aqua ? "light" : "dark").png")
            }
        }
        let ended = ResourceDetailController(section: .memory, session: f.session, monitoring: service, processes: processes)
        ended.showWindow(nil); f.session.close(); ended.refresh()
        XCTAssertTrue(descendants(ended.window!.contentView!).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("原连接已断开或重连") })
        ended.close()
    }
    private func capture(_ window: NSWindow, name: String) throws {
        guard let directory = UITestEvidence.directory else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), URL(fileURLWithPath: directory).appendingPathComponent(name).path]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }
}
