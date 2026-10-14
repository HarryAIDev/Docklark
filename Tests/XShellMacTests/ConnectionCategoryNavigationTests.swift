import AppKit
import XCTest
@testable import XShellMac

@MainActor
final class ConnectionCategoryNavigationTests: XCTestCase {
    func testCategoriesUseHorizontalControlWithoutRotatedNativeTabs() async throws {
        _ = NSApplication.shared
        let editor = ConnectionEditorController()
        defer { editor.window?.close() }
        let window = try XCTUnwrap(editor.window); window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.categoryTabs.tabViewType, .noTabsBezelBorder)
        XCTAssertEqual(editor.categoryPicker.segmentCount, 4)
        XCTAssertEqual(editor.categoryPicker.frameRotation, 0)
        XCTAssertEqual(editor.categoryPicker.boundsRotation, 0)
        XCTAssertGreaterThan(editor.categoryPicker.frame.width, editor.categoryPicker.frame.height)
        XCTAssertEqual(editor.categoryPicker.selectedSegment, 0)
        for index in 0..<4 { XCTAssertEqual(editor.categoryPicker.label(forSegment: index), editor.categoryTabs.tabViewItems[index].label) }
    }
    func testCategorySelectionSynchronizesInBothDirectionsAndKeepsInput() async throws {
        _ = NSApplication.shared
        let editor = ConnectionEditorController()
        defer { editor.window?.close() }
        editor.nameField.stringValue = "未保存的名称"; editor.hostField.stringValue = "example.test"
        for _ in 0..<3 {
            for index in 0..<4 {
                editor.categoryPicker.selectedSegment = index; editor.categoryChanged()
                XCTAssertTrue(editor.categoryTabs.selectedTabViewItem === editor.categoryTabs.tabViewItems[index])
            }
            editor.categoryTabs.selectTabViewItem(at: 0)
            XCTAssertEqual(editor.categoryPicker.selectedSegment, 0)
        }
        XCTAssertEqual(editor.nameField.stringValue, "未保存的名称")
        XCTAssertEqual(editor.hostField.stringValue, "example.test")
    }
    func testBasicRowsFitBelowHorizontalNavigation() async throws {
        _ = NSApplication.shared
        let editor = ConnectionEditorController()
        defer { editor.window?.close() }
        let window = try XCTUnwrap(editor.window); window.makeKeyAndOrderFront(nil)
        let root = try XCTUnwrap(window.contentView); root.layoutSubtreeIfNeeded()
        let page = try XCTUnwrap(editor.categoryTabs.selectedTabViewItem?.view)
        XCTAssertEqual(editor.formRows.count, 11)
        for row in editor.formRows {
            let rect = row.convert(row.bounds, to: page)
            XCTAssertGreaterThanOrEqual(rect.minY, page.bounds.minY - 1)
            XCTAssertLessThanOrEqual(rect.maxY, page.bounds.maxY + 1)
            XCTAssertGreaterThan(rect.width, 600)
        }
    }
}
