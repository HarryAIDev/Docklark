import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import Docklark

@MainActor
final class LiveSearchRegressionTests: XCTestCase {
    private func expectTrue(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(value, file: file, line: line) }
    private func expectFalse(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertFalse(value, file: file, line: line) }
    private func terminal() -> DocklarkTerminalView {
        _ = NSApplication.shared
        let view = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        view.suspendsRenderingWhenNotVisible = false
        return view
    }
    @discardableResult
    private func install(_ view: TerminalView, _ query: String = "target", current: Int? = nil) -> TerminalSearchSnapshot {
        let snapshot = view.searchSnapshot(query)
        XCTAssertTrue(view.setSearchHighlights(snapshot, current: current, palette: SearchColorSettings.shared.palette))
        return snapshot
    }
    func testFrameCaptureAfterOutputNeverSeesAnEmptyHighlightGap() async throws {
        let view = terminal(); view.feed(text: "target\r\n")
        _ = install(view, current: 0)
        for _ in 0..<20 {
            view.feed(text: "other output\r\n")
            // The same value capture used by both rendering backends, before
            // the host's 250 ms counter refresh (no sleeps/reinstall here).
            let state = view.withTerminal { _ in SnapshotSelectionState(selection: nil, search: view.search) }
            XCTAssertEqual(state.searchHighlights.count, 1)
            XCTAssertEqual(state.searchHighlights.current, 0)
            XCTAssertFalse(state.searchHighlights.rows.isEmpty)
        }
    }
    func testUnchangedHistoryIsNotRematchedAndNewMatchesAppearImmediately() async throws {
        let view = terminal(); view.feed(text: String(repeating: "target\r\n", count: 200))
        let old = install(view)
        view.feed(text: "target\r\n")
        XCTAssertEqual(view.searchHighlightSummary.total, old.matches.count + 1)
        let recomputed = view.withTerminal { _ in view.search.lastHighlightRecomputedLineCount }
        XCTAssertLessThanOrEqual(recomputed, 2)
    }
    func testOverwriteRemovesObsoleteHighlightsButRejectsStaleCoordinateSnapshots() async throws {
        let view = terminal(); view.feed(text: "target target")
        let old = install(view, current: 0)
        view.feed(text: "\rxxxxxx")
        XCTAssertEqual(view.searchHighlightSummary.total, 1)
        XCTAssertNil(view.searchHighlightSummary.current)
        XCTAssertFalse(view.setSearchHighlights(old, current: 0, palette: SearchColorSettings.shared.palette))
        XCTAssertFalse(view.revealSearchMatch(old, index: 0))
    }
    func testWideSoftWrapSelectionAndClipboardRemainIndependent() async throws {
        let view = terminal(); let cols = view.terminalDimensions.cols
        view.feed(text: String(repeating: "x", count: cols - 2) + "中文😀tail\r\n")
        view.selectAll(); let clipboard = NSPasteboard.general.changeCount
        let before = install(view, "中文😀tail", current: 0)
        XCTAssertEqual(before.matches.count, 1)
        view.feed(text: "unrelated\r\n")
        XCTAssertEqual(view.searchHighlightSummary.total, 1)
        XCTAssertEqual(view.searchHighlightSummary.current, 0)
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard)
    }
    func testClearingHighlightsStopsAutomaticReappearance() async throws {
        let view = terminal(); view.feed(text: "target\r\n")
        _ = install(view); view.clearSearchHighlights(); view.feed(text: "target\r\n")
        XCTAssertEqual(view.searchHighlightSummary.total, 0)
        XCTAssertEqual(install(view).matches.count, 2)
    }
    func testMultipleFindLayersRevalidateOutputAndPrioritizeFocusedKeyword() async throws {
        let view = terminal()
        view.feed(text: "异常 192.0.2.17\r\n异常 192.0.2.18\r\n")
        let first = await view.searchSnapshotAsync("异常")
        let previous = try XCTUnwrap(first)
        view.feed(text: "\u{1B}[1A\r正常")
        let second = await view.searchSnapshotAsync("异常 192.0.2.17", slot: 1)
        let focused = try XCTUnwrap(second)
        let settings = SearchColorSettings.shared
        XCTAssertFalse(view.setSearchHighlights(previous, current: 1, palette: settings.palette))
        XCTAssertTrue(view.setSearchHighlights([(1, focused, 0, settings.palette(for: 1)), (0, previous, nil, settings.palette)]))
        let state = view.withTerminal { _ in SnapshotSelectionState(selection: nil, search: view.search) }
        XCTAssertEqual(state.searchHighlights.palette, settings.palette(for: 1))
        XCTAssertEqual(state.searchHighlights.current, 0)
        XCTAssertEqual(state.persistentHighlights.first?.highlights.count, 1)
        XCTAssertEqual(view.searchHighlightSummary.total, 2)
        XCTAssertFalse(view.revealSearchMatch(focused, index: 0))
        XCTAssertTrue(view.revealSearchMatch(focused, index: 0, slot: 1))
        view.clearSearchHighlights()
        view.feed(text: "\r\n异常 192.0.2.17\r\n")
        XCTAssertEqual(view.searchHighlightSummary.total, 0)
        XCTAssertTrue(view.withTerminal { _ in view.search.findSlots.isEmpty })
    }
    func testInitiallyEmptyResultStartsHighlightingWhenMatchArrives() async throws {
        let view = terminal(); view.feed(text: "nothing\r\n")
        _ = install(view)
        view.feed(text: "target\r\n")
        XCTAssertEqual(view.searchHighlightSummary.total, 1)
    }
    func testOutputDoesNotResetControllerNavigationCursor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = NSApplication.shared
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        workspace.open(ConnectionProfile(name: "offline", host: "example.invalid", username: "offline"), startImmediately: false)
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        let session = try XCTUnwrap(workspace.selected); session.terminal.feed(text: "target target\r\n")
        let finder = TerminalSearchController(workspace: workspace)
        defer { finder.window?.close() }
        finder.query.stringValue = "target"
        expectTrue(await finder.find(backward: false)); XCTAssertEqual(finder.currentMatch?.index, 0)
        session.terminal.feed(text: "new output\r\n")
        expectTrue(await finder.refreshMatches()); XCTAssertEqual(finder.currentMatch?.index, 0)
        expectTrue(await finder.find(backward: false)); XCTAssertEqual(finder.currentMatch?.index, 1)
    }
    func testVisibleMatchKeepsBackgroundPixelsAcrossOutputFrames() async throws {
        let view = terminal()
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.feed(text: "target\r\n"); _ = install(view)
        for _ in 0..<5 {
            view.feed(text: "other\r\n"); view.frameTick(); view.displayIfNeeded()
            let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width),
                pixelsHigh: Int(view.bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            view.cacheDisplay(in: view.bounds, to: image)
            let color = SearchColorSettings.color(SearchColorSettings.shared.matchRGB).usingColorSpace(.sRGB)!
            var pixels = 0
            for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: image.pixelsWide, by: 2) {
                    guard let value = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if abs(value.redComponent - color.redComponent) < 0.025 &&
                       abs(value.greenComponent - color.greenComponent) < 0.025 &&
                       abs(value.blueComponent - color.blueComponent) < 0.025 { pixels += 1 }
                }
            }
            XCTAssertGreaterThan(pixels, 10)
        }
    }
}
