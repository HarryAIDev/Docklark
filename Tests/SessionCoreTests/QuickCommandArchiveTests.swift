import Foundation
import XCTest
@testable import SessionCore

final class QuickCommandArchiveTests: XCTestCase {
    func testPlaintextRoundTripPreservesAllCommandSettingsAndEmptyGroups() throws {
        var template = QuickCommand(name: "部署模板", group: "生产", text: "echo {{target}}\npwd", mode: .execute, dangerous: true)
        template.templateEnabled = true; template.parameters = [CommandParameter(name: "target", raw: true, sensitive: true)]
        template.detail = "多行说明\n保留原文"; template.pinned = true
        let send = QuickCommand(name: "仅发送", text: "echo ready", mode: .send)
        var snippet = QuickCommand(name: "加密片段", group: "私密", mode: .send)
        snippet.secretReference = UUID()
        var catalog = Catalog(); catalog.commands = [template, send, snippet]
        catalog.commandGroups = ["空分组"]
        catalog.connections = [ConnectionProfile(name: "excluded", host: "example.invalid", username: "fixture")]
        let archive = QuickCommandArchive(catalog: catalog), data = try archive.encoded()
        let decoded = try QuickCommandArchive.decode(data)
        XCTAssertEqual(decoded.commands, [template, send])
        XCTAssertEqual(decoded.groups, catalog.allCommandGroups)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["format", "version", "groups", "commands"])
        XCTAssertEqual(object["format"] as? String, "Docklark.quickCommands")
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("echo {{target}}"))
        XCTAssertFalse(json.contains("secretReference")); XCTAssertFalse(json.contains(snippet.id.uuidString))
        let restored = try decoded.appending(to: Catalog()).catalog
        XCTAssertEqual(restored.commands, [template, send]); XCTAssertTrue(restored.commandGroups.contains("空分组"))
        XCTAssertTrue(restored.connections.isEmpty)
    }

    func testMergeRetainsExistingDataAndOrderRemapsConflictsAndIsIdempotent() throws {
        let original = QuickCommand(name: "same name", group: "A", text: "pwd", mode: .preview)
        var catalog = Catalog(); catalog.commands = [original]; catalog.commandGroups = ["local empty"]
        catalog.connections = [ConnectionProfile(name: "fixture", host: "example.invalid", username: "fixture")]
        catalog.connectionFolders = ["local folder"]; catalog.favoriteOrder = catalog.connections.map(\.id)
        var conflicting = original; conflicting.text = "ls"
        var duplicate = original; duplicate.id = UUID()
        let last = QuickCommand(name: "last", group: "new group", text: "date", mode: .send)
        var source = Catalog(); source.commands = [conflicting, duplicate, last]; source.commandGroups = ["imported empty"]
        let archive = QuickCommandArchive(catalog: source)
        let result = try archive.appending(to: catalog)
        XCTAssertEqual(result.importedIDs.count, 2); XCTAssertEqual(result.skippedCount, 1)
        XCTAssertEqual(result.catalog.commands.first, original)
        XCTAssertEqual(result.catalog.commands.map(\.text), ["pwd", "ls", "date"])
        XCTAssertNotEqual(result.catalog.commands[1].id, original.id)
        XCTAssertEqual(result.catalog.commands[2], last)
        XCTAssertTrue(result.catalog.commandGroups.contains("local empty"))
        XCTAssertTrue(result.catalog.commandGroups.contains("imported empty"))
        XCTAssertEqual(result.catalog.connections, catalog.connections)
        XCTAssertEqual(result.catalog.connectionFolders, catalog.connectionFolders)
        XCTAssertEqual(result.catalog.favoriteOrder, catalog.favoriteOrder)
        let again = try archive.appending(to: result.catalog)
        XCTAssertTrue(again.importedIDs.isEmpty); XCTAssertEqual(again.skippedCount, 3)
        XCTAssertEqual(again.catalog, result.catalog)
    }

    func testSameNameWithDifferentSettingsIsPreservedAndDuplicatesWithinFileAreSkipped() throws {
        let original = QuickCommand(name: "status", text: "pwd")
        var changed = original; changed.id = UUID(); changed.dangerous = true
        var duplicate = changed; duplicate.id = UUID()
        var source = Catalog(); source.commands = [original, changed, duplicate]
        let result = try QuickCommandArchive(catalog: source).appending(to: Catalog())
        XCTAssertEqual(result.catalog.commands, [original, changed])
        XCTAssertEqual(result.skippedCount, 1)
    }

    func testEmptyGroupOnlyArchiveCanBeImported() throws {
        var source = Catalog(); source.commandGroups = ["empty"]
        let result = try QuickCommandArchive.decode(QuickCommandArchive(catalog: source).encoded()).appending(to: Catalog())
        XCTAssertEqual(result.catalog.allCommandGroups, [CommandGroup.defaultName, "empty"])
        XCTAssertTrue(result.catalog.commands.isEmpty)
    }

    func testRejectsWrongFormatFutureVersionDamagedJSONAndVaultReferences() throws {
        var source = Catalog(); source.commands = [QuickCommand(name: "valid", text: "pwd")]
        let valid = QuickCommandArchive(catalog: source)
        var wrong = valid; wrong.format = "Docklark.connections"
        XCTAssertThrowsError(try QuickCommandArchive.decode(JSONEncoder().encode(wrong)))
        wrong = valid; wrong.version = 2
        XCTAssertThrowsError(try QuickCommandArchive.decode(JSONEncoder().encode(wrong)))
        XCTAssertThrowsError(try QuickCommandArchive.decode(Data("not JSON".utf8)))
        XCTAssertThrowsError(try QuickCommandArchive.decode(Data(#"{"format":"Docklark.quickCommands","version":1}"#.utf8)))
        var snippet = QuickCommand(name: "secret", mode: .send); snippet.secretReference = UUID()
        wrong = valid; wrong.commands = [snippet]
        XCTAssertThrowsError(try wrong.encoded())
        XCTAssertThrowsError(try QuickCommandArchive.decode(JSONEncoder().encode(wrong)))
    }

    func testRejectsInvalidCommandsDuplicateIDsGroupsAndSizeLimits() throws {
        var source = Catalog(); source.commands = [QuickCommand(name: "valid", text: "pwd")]
        let valid = QuickCommandArchive(catalog: source)
        var invalid = valid; invalid.commands[0].text = "\u{1b}[2J"
        XCTAssertThrowsError(try invalid.appending(to: Catalog()))
        invalid = valid; invalid.commands.append(invalid.commands[0])
        XCTAssertThrowsError(try invalid.encoded())
        invalid = valid; invalid.groups = ["duplicate", "duplicate"]
        XCTAssertThrowsError(try invalid.encoded())
        invalid = valid; invalid.groups = ["\n"]
        XCTAssertThrowsError(try invalid.encoded())
        XCTAssertThrowsError(try QuickCommandArchive.decode(Data(repeating: 0x20, count: QuickCommandArchive.maximumBytes + 1)))
        source.commands = (0..<129).map { QuickCommand(name: "large \($0)", text: String(repeating: "x", count: 65_536)) }
        XCTAssertThrowsError(try QuickCommandArchive(catalog: source).encoded())
    }

    func testMergedCatalogLimitIsCheckedBeforeReturningAnyChanges() throws {
        var existing = Catalog()
        existing.commands = (0..<10_000).map { QuickCommand(name: "\($0)", text: "pwd") }
        var source = Catalog(); source.commands = [QuickCommand(name: "overflow", text: "ls")]
        XCTAssertThrowsError(try QuickCommandArchive(catalog: source).appending(to: existing))
        XCTAssertEqual(existing.commands.count, 10_000)
    }
}
