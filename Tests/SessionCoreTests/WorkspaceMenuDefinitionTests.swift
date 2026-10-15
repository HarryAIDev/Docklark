import XCTest
@testable import SessionCore

final class WorkspaceMenuDefinitionTests: XCTestCase {
    private var commands: [WorkspaceMenuCommand] {
        WorkspaceMenuSection.allCases.flatMap(\.entries).compactMap {
            if case .command(let command) = $0 { return command }; return nil
        }
    }
    func testSevenSectionsMatchReferenceOrder() {
        XCTAssertEqual(WorkspaceMenuSection.allCases.map(\.title), [L10n.text("common.file"), L10n.text("common.edit"), L10n.text("workspace_menu_definition.view"), L10n.text("workspace_menu_definition.tools"), L10n.text("workspace_menu_definition.tabs"), L10n.text("workspace_menu_definition.window"), L10n.text("workspace_menu_definition.help")])
    }
    func testEveryCommandIsReachableExactlyOnce() {
        XCTAssertEqual(Set(commands), Set(WorkspaceMenuCommand.allCases))
        XCTAssertEqual(commands.count, Set(commands).count)
    }
    func testEveryDynamicSubmenuIsReachableExactlyOnce() {
        let submenus = WorkspaceMenuSection.allCases.flatMap(\.entries).compactMap { entry -> WorkspaceMenuSubmenu? in
            if case .submenu(let submenu) = entry { return submenu }; return nil
        }
        XCTAssertEqual(Set(submenus), Set(WorkspaceMenuSubmenu.allCases))
        XCTAssertEqual(submenus.count, Set(submenus).count)
    }
    func testShortcutsHaveNoCollisions() {
        let shortcuts = commands.compactMap(\.shortcut)
        XCTAssertEqual(shortcuts.count, Set(shortcuts).count)
        XCTAssertTrue(shortcuts.allSatisfy { $0.key.count == 1 && !$0.modifiers.isEmpty })
    }
    func testExistingShortcutsRemainStable() {
        XCTAssertEqual(WorkspaceMenuCommand.newWindow.shortcut, .init("n"))
        XCTAssertEqual(WorkspaceMenuCommand.newTab.shortcut, .init("t"))
        XCTAssertEqual(WorkspaceMenuCommand.connections.shortcut, .init("o"))
        XCTAssertEqual(WorkspaceMenuCommand.closeTab.shortcut, .init("w"))
        XCTAssertEqual(WorkspaceMenuCommand.commands.shortcut, .init(","))
        XCTAssertEqual(WorkspaceMenuCommand.reconnect.shortcut, .init("r", [.control, .shift]))
    }
    func testNoShortcutCapturesPlainControlKeysOrQuit() {
        for shortcut in commands.compactMap(\.shortcut) {
            XCTAssertNotEqual(shortcut.modifiers, [.control])
            XCTAssertNotEqual(shortcut, .init("q"))
        }
    }
    func testTextEditingUsesNativeResponderSelectors() {
        XCTAssertEqual(WorkspaceMenuCommand.undo.responderAction, "undo:")
        XCTAssertEqual(WorkspaceMenuCommand.redo.responderAction, "redo:")
        XCTAssertEqual(WorkspaceMenuCommand.cut.responderAction, "cut:")
        XCTAssertEqual(WorkspaceMenuCommand.copy.responderAction, "copy:")
        XCTAssertEqual(WorkspaceMenuCommand.paste.responderAction, "paste:")
        XCTAssertNil(WorkspaceMenuCommand.upload.responderAction)
    }
    func testNoDanglingOrAdjacentSeparators() {
        for section in WorkspaceMenuSection.allCases {
            XCTAssertNotEqual(section.entries.first, .separator)
            XCTAssertNotEqual(section.entries.last, .separator)
            for pair in zip(section.entries, section.entries.dropFirst()) {
                XCTAssertFalse(pair.0 == .separator && pair.1 == .separator)
            }
        }
    }
    func testFontSizesAreBounded() {
        XCTAssertEqual(WorkspaceMenuRules.fontSize(current: 14, delta: 1), 15)
        XCTAssertEqual(WorkspaceMenuRules.fontSize(current: 8, delta: -1), 8)
        XCTAssertEqual(WorkspaceMenuRules.fontSize(current: 48, delta: 1), 48)
        XCTAssertEqual(WorkspaceMenuRules.fontSize(current: 100, delta: -1), 48)
    }
    func testNonfiniteFontSizesUseDefault() {
        XCTAssertEqual(WorkspaceMenuRules.fontSize(current: .nan, delta: 1), 14)
        XCTAssertEqual(WorkspaceMenuRules.fontSize(current: 12, delta: .infinity), 14)
    }
    func testRemoteTitlesCannotInsertControlCharacters() {
        XCTAssertEqual(WorkspaceMenuRules.displayTitle("\n  主机\u{07}\u{1b}  \t"), "主机")
        XCTAssertEqual(WorkspaceMenuRules.displayTitle("\n\t\u{07}"), L10n.text("workspace_menu_definition.untitled"))
        XCTAssertEqual(WorkspaceMenuRules.displayTitle(String(repeating: "终", count: 500)).count, 80)
    }
}
