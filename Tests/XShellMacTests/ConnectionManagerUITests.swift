import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ConnectionManagerUITests: XCTestCase {
    private func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
    func testCategoryEditorKeepsAuthenticationRowsAndAddsSSHSections() async throws {
        _ = NSApplication.shared
        let controller = makeConnectionEditor(defaultGroup: "正式/数据库", groups: ["默认", "正式/数据库"])
        defer { controller.window?.close() }
        let window = try XCTUnwrap(controller.window); window.makeKeyAndOrderFront(nil)
        let root = try XCTUnwrap(window.contentView); root.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.categoryTabs.numberOfTabViewItems, 4)
        XCTAssertEqual(controller.groupPicker.titleOfSelectedItem, "正式/数据库")
        XCTAssertEqual(controller.formRows.count, 11)
        XCTAssertFalse(window.styleMask.contains(.resizable))
        let titles = descendants(root).compactMap { ($0 as? NSButton)?.title }
        XCTAssertTrue(titles.contains(L10n.text("connection_editor_controller.save_connect"))); XCTAssertTrue(titles.contains(L10n.text("common.save")))
    }
    func testManagerProvidesFoldersAndContextualFavoriteButton() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let profile = ConnectionProfile(name: "测试", host: "example.test", username: "tester", group: "正式/数据库", favorite: false, authentication: .interactive)
        XCTAssertTrue(store.upsert(profile))
        let controller = CatalogManagerController(kind: .connections, store: store)
        defer { controller.window?.close() }
        let root = try XCTUnwrap(controller.window?.contentView)
        let views = descendants(root)
        let outline = try XCTUnwrap(views.compactMap { $0 as? NSOutlineView }.first)
        XCTAssertGreaterThanOrEqual(outline.numberOfRows, 4)
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let favorite = try XCTUnwrap(views.compactMap { $0 as? ActionButton }.first { $0.title == L10n.text("catalog_manager_controller.add_to_favorites") })
        favorite.handler?()
        XCTAssertEqual(favorite.title, L10n.text("catalog_manager_controller.remove_from_favorites")); XCTAssertTrue(store.value.connections[0].favorite)
        XCTAssertTrue(store.modify { $0.connections.removeAll() })
        XCTAssertTrue(store.value.connectionFolders.contains("正式/数据库"))
    }
}
