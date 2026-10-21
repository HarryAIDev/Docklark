import Foundation
import XCTest
@testable import SessionCore

final class CommandGroupTests: XCTestCase {
    private func command(_ group: String, name: String = "命令") -> QuickCommand {
        QuickCommand(name: name, group: group, text: "printf test", mode: .execute, dangerous: true)
    }

    func testLegacyCatalogUsesCommandGroupsWithoutRewritingTheirNames() throws {
        let original = #"{"schemaVersion":1,"connections":[],"commands":[{"id":"00000000-0000-0000-0000-000000000001","name":"旧命令","group":" 生产/数据库 ","text":"pwd","mode":"preview","dangerous":false}]}"#
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(original.utf8))
        try catalog.validate()
        XCTAssertTrue(catalog.commandGroups.isEmpty)
        XCTAssertEqual(catalog.allCommandGroups, ["常用", " 生产/数据库 "])
        XCTAssertEqual(catalog.commands[0].group, " 生产/数据库 ")
        XCTAssertEqual(catalog.schemaVersion, 1)
    }

    func testEmptyGroupsRoundTripAndUseNaturalOrder() throws {
        var catalog = Catalog()
        for group in ["group10", "group2", "group1", "生产/数据库"] { try catalog.addCommandGroup(group) }
        let restored = try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(catalog))
        XCTAssertEqual(restored, catalog)
        XCTAssertTrue(restored.commands.isEmpty)
        XCTAssertEqual(restored.allCommandGroups.first, "常用")
        XCTAssertEqual(restored.allCommandGroups.filter { $0.hasPrefix("group") }, ["group1", "group2", "group10"])
        XCTAssertFalse(restored.allCommandGroups.contains("生产"))
    }

    func testNewNamesTrimWhitespaceAndRejectInvalidOrDuplicateNamesAtomically() throws {
        var catalog = Catalog(); try catalog.addCommandGroup(" 生产环境 ")
        XCTAssertTrue(catalog.allCommandGroups.contains("生产环境"))
        let before = catalog
        for name in ["", "   ", "\n生产", "生产\t", "a\u{1b}", String(repeating: "a", count: 257), String(repeating: "中", count: 86), " 生产环境 ", "常用"] {
            XCTAssertThrowsError(try catalog.addCommandGroup(name), name)
            XCTAssertEqual(catalog, before)
        }
        XCTAssertNoThrow(try catalog.addCommandGroup(String(repeating: "a", count: 256)))
    }

    func testDefaultGroupCannotBeRenamedOrDeleted() throws {
        var catalog = Catalog(); try catalog.addCommandGroup("其他")
        let before = catalog
        XCTAssertThrowsError(try catalog.renameCommandGroup("常用", to: "新名称"))
        XCTAssertThrowsError(try catalog.removeCommandGroup("常用", movingCommandsTo: "其他"))
        XCTAssertEqual(catalog, before)
    }

    func testRenameOnlyChangesExactGroupAndPreservesEveryCommandField() throws {
        var catalog = Catalog()
        catalog.commands = [command("生产"), command("生产/数据库"), command("生产", name: "另一个命令")]
        let before = catalog.commands
        try catalog.renameCommandGroup("生产", to: " 线上 ")
        XCTAssertEqual(catalog.commands.map(\.group), ["线上", "生产/数据库", "线上"])
        for index in before.indices {
            var expected = before[index]
            if expected.group == "生产" { expected.group = "线上" }
            XCTAssertEqual(catalog.commands[index], expected)
        }
        XCTAssertFalse(catalog.allCommandGroups.contains("生产"))
        try catalog.addCommandGroup("空组"); try catalog.renameCommandGroup("空组", to: "新空组")
        XCTAssertTrue(catalog.allCommandGroups.contains("新空组"))
    }

    func testRenameCollisionsAndMissingGroupsLeaveCatalogUnchanged() throws {
        var catalog = Catalog(); catalog.commands = [command("A"), command("B")]
        let before = catalog
        XCTAssertThrowsError(try catalog.renameCommandGroup("A", to: "B"))
        XCTAssertThrowsError(try catalog.renameCommandGroup("A", to: "常用"))
        XCTAssertThrowsError(try catalog.renameCommandGroup("missing", to: "C"))
        XCTAssertThrowsError(try catalog.renameCommandGroup("A", to: "\n"))
        XCTAssertEqual(catalog, before)
    }

    func testDeleteMovesAllCommandsAndRetainsOtherEmptyGroups() throws {
        var catalog = Catalog(); catalog.commands = [command("A"), command("A/child"), command("B")]
        try catalog.addCommandGroup("空组")
        let before = catalog.commands
        try catalog.removeCommandGroup("A", movingCommandsTo: "B")
        XCTAssertEqual(catalog.commands.map(\.group), ["B", "A/child", "B"])
        XCTAssertEqual(catalog.commands.map(\.id), before.map(\.id))
        XCTAssertFalse(catalog.allCommandGroups.contains("A"))
        XCTAssertTrue(catalog.allCommandGroups.contains("空组"))
        for index in before.indices {
            var expected = before[index]
            if expected.group == "A" { expected.group = "B" }
            XCTAssertEqual(catalog.commands[index], expected)
        }
        try catalog.removeCommandGroup("空组", movingCommandsTo: "常用")
        XCTAssertFalse(catalog.allCommandGroups.contains("空组"))
    }

    func testInvalidDeleteAndMoveDestinationsAreAtomic() throws {
        var catalog = Catalog(); catalog.commands = [command("A")]
        let before = catalog
        for destination in ["A", "missing"] {
            XCTAssertThrowsError(try catalog.removeCommandGroup("A", movingCommandsTo: destination))
        }
        XCTAssertThrowsError(try catalog.removeCommandGroup("missing", movingCommandsTo: "常用"))
        XCTAssertThrowsError(try catalog.moveCommands([catalog.commands[0].id], to: "missing"))
        XCTAssertThrowsError(try catalog.moveCommands([UUID()], to: "常用"))
        XCTAssertEqual(catalog, before)
    }

    func testBatchMovePreservesSourceGroupsCommandOrderAndMetadata() throws {
        var catalog = Catalog(); catalog.commands = [command("A"), command("B"), command("C")]
        let before = catalog.commands
        try catalog.moveCommands([before[0].id, before[2].id], to: "常用")
        XCTAssertEqual(catalog.commands.map(\.group), ["常用", "B", "常用"])
        XCTAssertTrue(catalog.allCommandGroups.contains("A")); XCTAssertTrue(catalog.allCommandGroups.contains("C"))
        for index in before.indices {
            var expected = before[index]
            if index != 1 { expected.group = "常用" }
            XCTAssertEqual(catalog.commands[index], expected)
        }
    }

    func testStoredGroupListRejectsDuplicatesInvalidNamesAndExcessiveSize() {
        var catalog = Catalog()
        for groups in [["A", "A"], [""], ["A\n"], (0..<10002).map(String.init)] {
            catalog.commandGroups = groups
            XCTAssertThrowsError(try catalog.validate())
        }
    }

    func testDisplayingDefaultAndCustomGroupsDoesNotChangeStorage() throws {
        var catalog = Catalog(); catalog.commands = [command("常用"), command("Common")]
        let before = try JSONEncoder().encode(catalog)
        XCTAssertEqual(CommandGroup.displayName("Common"), "Common")
        _ = CommandGroup.displayName("常用")
        XCTAssertEqual(catalog.commands.map(\.group), ["常用", "Common"])
        XCTAssertEqual(try JSONDecoder().decode(Catalog.self, from: before), catalog)
    }
}
