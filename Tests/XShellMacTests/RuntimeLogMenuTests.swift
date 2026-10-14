import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class RuntimeLogMenuTests: XCTestCase {
    func testLevelSelectionChangesCallbackAndCheckmarkWithoutWindow() throws {
        _ = NSApplication.shared
        var selected: RuntimeLog.Verbosity?
        let menu = RuntimeLogMenu.make(current: .info) { selected = $0 }
        XCTAssertEqual(menu.items.count, 2)
        XCTAssertEqual(menu.items[0].state, .on); XCTAssertEqual(menu.items[1].state, .off)
        let debug = menu.items[1]
        XCTAssertEqual(debug.identifier?.rawValue, "Docklark.LogLevel.debug")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(debug.action), to: debug.target, from: debug))
        XCTAssertEqual(selected, .debug)
        let rebuilt = RuntimeLogMenu.make(current: .debug, select: { _ in })
        XCTAssertEqual(rebuilt.items[0].state, .off); XCTAssertEqual(rebuilt.items[1].state, .on)
    }
    func testLevelMenuNeverCapturesTerminalShortcuts() {
        _ = NSApplication.shared
        let menu = RuntimeLogMenu.make(current: .info, select: { _ in })
        XCTAssertTrue(menu.items.allSatisfy { $0.keyEquivalent.isEmpty && $0.isEnabled })
    }
}
