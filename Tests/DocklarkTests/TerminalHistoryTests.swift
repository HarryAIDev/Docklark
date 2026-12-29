import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class TerminalHistoryTests: XCTestCase {
    private func expectTrue(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(value, file: file, line: line) }
    private func expectFalse(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertFalse(value, file: file, line: line) }
    private func settings() throws -> (TerminalHistorySettings, UserDefaults) {
        _ = NSApplication.shared
        let name = "Docklark.HistoryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return (TerminalHistorySettings(defaults: defaults), defaults)
    }
    private func terminal(_ settings: TerminalHistorySettings) -> DocklarkTerminalView {
        let view = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 240))
        view.historySettings = settings
        return view
    }
    private func output(_ terminal: DocklarkTerminalView) -> String { String(decoding: terminal.getBufferAsData(), as: UTF8.self) }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition())
    }
    func testThousandsOfLinesRetainedAndGlobalChangesPreserveNewestOutput() async throws {
        let (settings, defaults) = try settings()
        XCTAssertEqual(settings.lines, 10_000)
        let first = terminal(settings), second = terminal(settings)
        let text = (0..<6000).map { String(format: "HISTORY_%05d\r\n", $0) }.joined()
        first.feed(text: text); second.feed(text: text)
        try await wait { self.output(first).contains("HISTORY_05999") && self.output(second).contains("HISTORY_05999") }
        XCTAssertTrue(output(first).contains("HISTORY_00000")); XCTAssertTrue(output(second).contains("HISTORY_00000"))
        var invalidations = 0
        first.onHistoryChanged = { invalidations += 1 }; second.onHistoryChanged = { invalidations += 1 }
        XCTAssertTrue(settings.set(lines: 600)); XCTAssertEqual(invalidations, 2)
        for view in [first, second] {
            XCTAssertFalse(output(view).contains("HISTORY_00000")); XCTAssertTrue(output(view).contains("HISTORY_05999"))
        }
        XCTAssertTrue(settings.set(lines: 8000))
        XCTAssertFalse(output(first).contains("HISTORY_00000"))
        let restored = TerminalHistorySettings(defaults: defaults), future = terminal(restored)
        XCTAssertEqual(restored.lines, 8000)
        future.feed(text: text); try await wait { self.output(future).contains("HISTORY_05999") }
        XCTAssertTrue(output(future).contains("HISTORY_00000"))
        first.feed(text: "\u{1b}[?1049hALTERNATE_SCREEN")
        try await wait { self.output(first).contains("ALTERNATE_SCREEN") }
        settings.restoreDefaults()
        XCTAssertTrue(output(first).contains("ALTERNATE_SCREEN"))
        first.feed(text: "\u{1b}[?1049l")
        try await wait { self.output(first).contains("HISTORY_05999") }
    }
    func testSettingsRejectInvalidInputPersistAndRestoreDefault() throws {
        let (settings, defaults) = try settings()
        let controller = TerminalHistoryController(settings: settings)
        defer { controller.window?.close() }
        XCTAssertTrue(settings.set(lines: 5000))
        for text in ["", "0", "-5", "1.5", "abc", "100001", "9999999999999999999999"] {
            controller.input.stringValue = text
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            XCTAssertFalse(controller.saveButton.isEnabled)
            controller.save(); XCTAssertEqual(settings.lines, 5000)
        }
        for value in [0, -1, 100001] { XCTAssertFalse(settings.set(lines: value)); XCTAssertEqual(settings.lines, 5000) }
        controller.input.stringValue = "12000"; controller.save()
        XCTAssertEqual(TerminalHistorySettings(defaults: defaults).lines, 12000)
        settings.restoreDefaults(); XCTAssertEqual(controller.input.stringValue, "10000")
        XCTAssertEqual(TerminalHistorySettings(defaults: defaults).lines, 10000)
        XCTAssertTrue(WorkspaceMenuSection.window.entries.contains(.command(.terminalHistory)))
    }
    func testTrimmingRefreshesOpenSearchWithoutReplacingSession() async throws {
        let (settings, defaults) = try settings()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        defer { workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        workspace.open(ConnectionProfile(name: "历史搜索", host: "example.invalid", username: "offline"), startImmediately: false)
        let session = try XCTUnwrap(workspace.selected), generation = session.inputGeneration
        session.terminal.historySettings = settings
        session.terminal.feed(text: "OLD_MATCH\r\n" + String(repeating: "other line\r\n", count: 1000) + "NEW_MATCH\r\n")
        try await wait { self.output(session.terminal).contains("NEW_MATCH") }
        workspace.showSearch()
        let finder = try XCTUnwrap(workspace.searchController)
        finder.query.stringValue = "OLD_MATCH"; expectTrue(await finder.refreshMatches()); XCTAssertEqual(finder.matchCount, 1)
        finder.fields.add.performClick(nil)
        finder.query.stringValue = "NEW_MATCH"
        expectTrue(await finder.refreshMatches())
        XCTAssertEqual(finder.fields.entries.map(\.matchCount), [1, 1])
        settings.set(lines: 20)
        try await wait { finder.fields.entries.map(\.matchCount) == [0, 1] }
        XCTAssertEqual(session.terminal.searchHighlightSummary.total, 1)
        XCTAssertEqual(finder.matchCount, 1)
        XCTAssertTrue(workspace.selected === session); XCTAssertEqual(session.inputGeneration, generation)
        XCTAssertTrue(output(session.terminal).contains("NEW_MATCH"))
    }

    func testClearingHistoryRejectsSavedCoordinatesAndRefreshesTheSameQuery() async throws {
        let (settings, _) = try settings()
        let view = terminal(settings)
        view.feed(text: "OLD_MATCH\r\n" + String(repeating: "other line\r\n", count: 100) + "NEW_MATCH\r\n")
        try await wait { self.output(view).contains("NEW_MATCH") }
        let first = await view.searchSnapshotAsync("OLD_MATCH")
        let saved = try XCTUnwrap(first)
        XCTAssertEqual(saved.matches.count, 1)
        view.clearScrollback()
        XCTAssertFalse(view.revealSearchMatch(saved, index: 0))
        let fresh = await view.searchSnapshotAsync("OLD_MATCH")
        XCTAssertEqual(fresh?.matches.count, 0)
        XCTAssertTrue(output(view).contains("NEW_MATCH"))
    }
}
