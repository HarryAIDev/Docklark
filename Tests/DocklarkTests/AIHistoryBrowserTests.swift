import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AIHistoryBrowserTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func folder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AIHistoryBrowser-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }; return directory
    }
    private func wait(_ predicate: () -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while !predicate(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate()); if !predicate() { throw AIError.invalidHistory }
    }
    private func conversation(_ name: String, host: String = "host-a", profile: UUID? = nil) -> AIConversation {
        var value = AIConversation(profileID: profile, endpoint: host, title: name)
        value.messages = [.init(role: .user, text: "近期检索标记-" + name), .init(role: .assistant, text: "已完成\n```sh\npwd\n```")]
        return value
    }
    func testEncryptedStorePaginationRenameDeletionAndCorruptFilePreservation() async throws {
        let directory = try folder(), store = AIHistoryStore(directory: directory, vault: TestAIVault())
        let a = conversation("Alpha"), b = conversation("Beta"), c = conversation("Gamma", host: "host-b")
        for value in [a, b, c] { try await store.save(value) }
        let badID = UUID(), badURL = directory.appendingPathComponent(badID.uuidString + ".chat"); try Data("corrupt".utf8).write(to: badURL)
        var offset = 0, ids = Set<UUID>(), failed = 0
        repeat {
            let page = try await store.browse(offset: offset, limit: 2); ids.formUnion(page.entries.map(\.id)); failed += page.failed
            XCTAssertGreaterThan(page.nextOffset, offset); offset = page.nextOffset
            if !page.hasMore { break }
        } while true
        XCTAssertEqual(ids, [a.id, b.id, c.id]); XCTAssertEqual(failed, 1); XCTAssertTrue(FileManager.default.fileExists(atPath: badURL.path))
        try await store.rename(a.id, title: "Updated")
        let renamed = try await store.load(a.id); XCTAssertEqual(renamed.title, "Updated"); XCTAssertEqual(renamed.messages, a.messages)
        try await store.remove(a.id)
        do { try await store.save(a); XCTFail("A deleted history cannot be resurrected by a stale model") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(a.id.uuidString + ".chat").path))
        let remaining = try await store.load(b.id); XCTAssertEqual(remaining, b)
    }
    func testInlineListSearchScopePagingAndCloseAtBothWidthsAndThemes() async throws {
        _ = NSApplication.shared
        let profile = UUID(), values = [conversation("Alpha", profile: profile), conversation("Beta", host: "host-b"), conversation("Gamma", profile: profile)]
        let view = AIHistoryBrowserView(); var opened: UUID?, closed = false
        view.onOpen = { opened = $0.id }; view.onClose = { closed = true }
        view.loader = { offset in .init(entries: Array(values.dropFirst(offset).prefix(2)).map(AIHistorySummary.init), failed: 0, nextOffset: min(offset + 2, values.count), hasMore: offset + 2 < values.count) }
        view.updateConnection(endpoint: "host-a", profileID: profile, currentID: nil)
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 440, height: 700), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; pin(view, to: window.contentView!, inset: 12); window.makeKeyAndOrderFront(nil)
        defer { view.cancel(); window.close() }
        view.reload(); try await wait { view.visibleEntries.count == 2 }
        view.search.stringValue = "近期检索标记-Beta"
        NSApp.sendAction(try XCTUnwrap(view.search.action), to: view.search.target, from: view.search)
        XCTAssertNil(opened, "输入搜索词只筛选，不能立即打开首条记录")
        XCTAssertEqual(view.visibleEntries.map(\.id), [values[1].id])
        view.scope.selectItem(at: 1); view.applyFilter(); XCTAssertTrue(view.visibleEntries.isEmpty)
        view.search.stringValue = ""; view.applyFilter(); XCTAssertEqual(view.visibleEntries.map(\.id), [values[0].id])
        view.scope.selectItem(at: 0); view.applyFilter()
        let more = try XCTUnwrap(descendants(view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.History.More" }); more.performClick(nil)
        try await wait { view.visibleEntries.count == 3 }
        view.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertTrue(view.control(view.search, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(opened, view.visibleEntries[1].id)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            for width in [360.0, 540] {
                window.appearance = NSAppearance(named: theme); window.setContentSize(NSSize(width: width, height: 700)); window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30)); XCTAssertFalse(view.hasAmbiguousLayout)
                XCTAssertEqual(view.table.numberOfRows, 3)
                for control in descendants(view) where control is NSTextField || control is NSButton {
                    guard !control.isHiddenOrHasHiddenAncestor else { continue }
                    let frame = control.convert(control.bounds, to: view)
                    XCTAssertGreaterThanOrEqual(frame.minX, -1); XCTAssertLessThanOrEqual(frame.maxX, view.bounds.maxX + 1)
                }
                if let path = UITestEvidence.directory {
                    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                    let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), path + "/history-\(Int(width))-\(theme == .aqua ? "light" : "dark").png"]; try capture.run(); capture.waitUntilExit()
                }
            }
        }
        let close = try XCTUnwrap(descendants(view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.History.Close" }); close.performClick(nil); XCTAssertTrue(closed)
    }
    func testForeignHistoryIsReadOnlyAndReturningKeepsOriginalDraftAndTarget() async throws {
        _ = NSApplication.shared
        let directory = try folder(), store = AIStore(directory: directory.appendingPathComponent("AI"), vault: TestAIVault())
        let foreign = conversation("Other host", host: "host-b"); try await store.history.save(foreign)
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")), allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        let transport = ControlledAITransport(), assistant = AIAssistantController(workspace: workspace, store: store, client: AIClient(transport: transport))
        let environment = AIEnvironmentSnapshot(target: nil, profileID: nil, endpoint: "host-a", title: "A", context: "")
        assistant.model.follow(environment); assistant.input.replaceDraft(with: "KEEP_DRAFT_7429")
        let id = assistant.model.activeID
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 460, height: 720), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = assistant; window.makeKeyAndOrderFront(nil)
        defer { assistant.stop(); window.close(); workspace.close() }
        let history = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.History" }); history.performClick(nil)
        let browser = try XCTUnwrap(descendants(assistant.view).compactMap { $0 as? AIHistoryBrowserView }.first)
        try await wait { browser.visibleEntries.count == 1 }; browser.openSelected()
        try await wait { descendants(browser).contains { $0.identifier?.rawValue == "Docklark.AI.History.ReadOnly" } }
        XCTAssertEqual(assistant.model.activeID, id); XCTAssertEqual(assistant.model.environment, environment); XCTAssertEqual(transport.count, 0)
        let commands = descendants(browser).compactMap { $0 as? NSButton }.filter { ["Docklark.AI.StageCommand", "Docklark.AI.ExecuteCommand"].contains($0.identifier?.rawValue ?? "") }
        XCTAssertEqual(commands.count, 2); XCTAssertTrue(commands.allSatisfy { !$0.isEnabled })
        let close = try XCTUnwrap(descendants(browser).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.AI.History.Close" }); close.performClick(nil)
        XCTAssertFalse(assistant.input.isHiddenOrHasHiddenAncestor); XCTAssertEqual(assistant.input.string, "KEEP_DRAFT_7429")
        XCTAssertEqual(assistant.model.activeID, id); XCTAssertEqual(transport.count, 0)
    }
}
