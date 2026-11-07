import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AIExperienceRefreshTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func testAnswerTableHasExactColumnsAllRowsWrappingAndOnlyOuterVerticalScroll() async throws {
        _ = NSApplication.shared
        let rows = (0..<140).map { [String($0), "服务 \($0)", $0 == 0 ? String(repeating: "这是一段需要完整展示而不能截断的中文说明。", count: 5) : "正常运行"] }
        let result = AIMarkdownTable(headers: ["编号", "服务", "状态说明"], rows: rows)
        let view = AIResultTableView(result)
        let outer = WheelRecorder(); outer.hasVerticalScroller = true
        let document = ToolDocumentStack(views: [view]); document.orientation = .vertical
        outer.documentView = document; document.translatesAutoresizingMaskIntoConstraints = false
        document.widthAnchor.constraint(equalTo: outer.contentView.widthAnchor).isActive = true
        view.widthAnchor.constraint(equalTo: document.widthAnchor).isActive = true
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 520, height: 740), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; pin(outer, to: window.contentView!); window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for width in [360.0, 520, 900] {
            window.setContentSize(NSSize(width: width, height: 740)); window.contentView?.layoutSubtreeIfNeeded(); view.layoutSubtreeIfNeeded()
            let table = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTableView }.first)
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            XCTAssertEqual(table.numberOfColumns, 3); XCTAssertEqual(table.numberOfRows, 140)
            XCTAssertFalse(scroll.hasVerticalScroller); XCTAssertGreaterThan(scroll.frame.height, 140 * 30)
            XCTAssertEqual(table.rect(ofColumn: 2).maxX, scroll.contentSize.width, accuracy: 1)
            XCTAssertGreaterThan(table.rect(ofRow: 0).height, table.rect(ofRow: 1).height)
            XCTAssertFalse(view.hasAmbiguousLayout)
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -80, wheel2: 0, wheel3: 0))
            let oldOrigin = scroll.contentView.bounds.minY
            table.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg))); XCTAssertGreaterThan(outer.events, 0)
            XCTAssertEqual(scroll.contentView.bounds.minY, oldOrigin, accuracy: 0.1)
        }
        try await Task.sleep(for: .milliseconds(600))
        outer.contentView.scroll(to: .zero); outer.reflectScrolledClipView(outer.contentView)
        try await Task.sleep(for: .milliseconds(100))
        let firstTable = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTableView }.first)
        let firstClip = try XCTUnwrap(firstTable.enclosingScrollView?.contentView)
        XCTAssertEqual(firstClip.bounds.minY, -firstClip.contentInsets.top, accuracy: 0.1, "首行必须显示在固定表头之下")
        if let path = UITestEvidence.directory {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(window.windowNumber), path + "/answer-table-full-height.png"]
            try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
    }
    func testProviderPageHasBrandCardsAndAgentConfigurationInBothThemes() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ai-page-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-6.1-terra"; provider.enabledModels = [provider.model, "gpt-5-mini"]
        try await store.save(provider, credentials: .init(apiKey: "fixture-api-credential"), makeDefault: true)
        let controller = AISettingsController(store: store); defer { controller.close() }
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            controller.window?.appearance = NSAppearance(named: theme); controller.present()
            let deadline = Date().addingTimeInterval(3)
            while !controller.keyField.isEnabled && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(controller.keyField.isEnabled)
            try await Task.sleep(for: .milliseconds(100)); controller.window?.contentView?.layoutSubtreeIfNeeded()
            let content = try XCTUnwrap(controller.window?.contentView)
            XCTAssertFalse(content.hasAmbiguousLayout)
            XCTAssertTrue(descendants(content).contains { $0 is AIProviderBrandView })
            XCTAssertTrue(descendants(content).contains { $0.identifier?.rawValue == "Docklark.AI.Settings.AddProvider" })
            try capture(controller.window!, name: "provider-page-\(theme == .aqua ? "light" : "dark").png")
        }
        controller.present(showAgents: true); controller.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(descendants(controller.window!.contentView!).contains { $0.identifier?.rawValue == "Docklark.Codex.Check" && !$0.isHiddenOrHasHiddenAncestor })
        try capture(controller.window!, name: "codex-agent-page.png")
    }
    private func capture(_ window: NSWindow, name: String) throws {
        guard let directory = UITestEvidence.directory else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory + "/" + name]
        try process.run(); process.waitUntilExit()
    }
}

@MainActor
private final class WheelRecorder: NSScrollView {
    var events = 0
    override func scrollWheel(with event: NSEvent) { events += 1; super.scrollWheel(with: event) }
}
