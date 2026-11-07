import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AIAdaptiveTableTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func testManualModelsCanBeAddedAfterCloudCatalogIsUnavailable() {
        let selection = AIModelSelectionView(frame: .zero)
        selection.configure(["gemini-3.8-flash"], selected: ["gemini-3.8-flash"], windows: [:], detected: [:])
        XCTAssertTrue(selection.addModel("gemini-4-argon")); XCTAssertTrue(selection.addModel("gemini-4-argon"))
        XCTAssertEqual(selection.catalog.count, 2)
        XCTAssertEqual(selection.selected, ["gemini-3.8-flash", "gemini-4-argon"])
        XCTAssertFalse(selection.addModel("invalid\nmodel")); XCTAssertFalse(selection.addModel("text-embedding-3-small"))
    }
    func testContentDemandLeavesRoomForLongResultsAndRoundsExactly() {
        for width in [143.0, 361, 470, 521, 900] {
            let values = AIAnswerTableColumnLayout.widths(available: width, preferred: [85, 620])
            XCTAssertEqual(values.reduce(0, +), max(floor(width), 160))
            XCTAssertTrue(values.allSatisfy { $0 >= 80 && $0 == floor($0) })
            if width >= 361 { XCTAssertGreaterThan(values[1], values[0] * 2) }
        }
        let values = AIAnswerTableColumnLayout.widths(available: 520, preferred: [80, 110, 700])
        XCTAssertGreaterThan(values[2], values[0] + values[1])
        XCTAssertEqual(values.reduce(0, +), 520)
        XCTAssertEqual(AIAnswerTableColumnLayout.widths(available: 400, preferred: []), [])
    }
    func testAdaptiveTableUsesRenderedContentKeepsLastRowAndStableStreamingWidths() async throws {
        _ = NSApplication.shared
        let result = AIMarkdownTable(headers: ["指标", "检查结果"], rows: [["负载", "1、5、15 分钟负载均为 0.00；共 4 个逻辑 CPU"], ["内存", "总计约 39.2 GiB，可用约 34.4 GiB"], ["交换空间", "已用约 0.9 GiB，占总量约 2.2%"]])
        let view = AIResultTableView(result, allowsExport: false)
        let root = NSStackView(views: [view, NSView()]); root.orientation = .vertical; root.alignment = .leading
        view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 470, height: 600), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; pin(root, to: window.contentView!); window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func layout() async throws {
            for _ in 0..<4 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        }
        try await layout()
        let table = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTableView }.first)
        let initial = table.tableColumns.map(\.width)
        XCTAssertLessThan(initial[0], 150); XCTAssertGreaterThan(initial[1], 300)
        var updated = result
        for count in 1...12 {
            updated = .init(headers: result.headers, rows: Array(result.rows.dropLast()) + [["交换空间", String(repeating: "最后一行的新内容", count: count)]])
            view.update(updated, allowsExport: false); try await layout()
            XCTAssertEqual(table.tableColumns.map(\.width), initial, "同一未完成行逐字输出不能反复调整列宽")
        }
        view.update(updated, allowsExport: true); try await layout()
        XCTAssertEqual(table.numberOfColumns, 2); XCTAssertFalse(try XCTUnwrap(table.enclosingScrollView).hasHorizontalScroller)
        XCTAssertGreaterThan(table.rect(ofRow: 2).height, table.rect(ofRow: 0).height)
        for width in [361.0, 521, 900] {
            window.setContentSize(NSSize(width: width, height: 600)); try await layout()
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            XCTAssertEqual(table.rect(ofColumn: 1).maxX, floor(scroll.contentSize.width), accuracy: 0.5)
            XCTAssertLessThanOrEqual(table.rect(ofRow: 2).maxY, scroll.documentVisibleRect.maxY + 0.5)
        }
    }
}
