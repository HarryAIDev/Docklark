import Foundation
import XCTest
@testable import SessionCore

final class ConnectionFolderColorTests: XCTestCase {
    private func catalog() throws -> Catalog {
        var catalog = Catalog()
        catalog.connections = [ConnectionProfile(name: "web", host: "web.example.test", username: "demo", group: "生产/云/集群"),
                               ConnectionProfile(name: "test", host: "test.example.test", username: "demo", group: "测试")]
        try catalog.setConnectionFolderColor(0xE57373, for: "生产")
        try catalog.setConnectionFolderColor(0x64B5F6, for: "测试")
        return catalog
    }
    func testNearestAncestorInheritanceAndConnectionOverride() throws {
        var value = try catalog()
        XCTAssertEqual(value.tabColor(for: value.connections[0]), 0xE57373)
        try value.setConnectionFolderColor(0xFFB74D, for: "生产/云")
        XCTAssertEqual(value.connectionFolderColor(for: "生产/云/集群"), 0xFFB74D)
        value.connections[0].tabColorRGB = 0x81C784
        XCTAssertEqual(value.tabColor(for: value.connections[0]), 0x81C784)
        try value.setConnectionFolderColor(nil, for: "生产/云")
        XCTAssertEqual(value.connectionFolderColor(for: "生产/云/集群"), 0xE57373)
        XCTAssertNil(value.connectionFolderColor(for: "生产备份"))
    }
    func testRenameMovesOnlyColorSubtreeAndFailuresAreAtomic() throws {
        var value = try catalog()
        try value.setConnectionFolderColor(0xFFB74D, for: "生产/云")
        let original = value
        XCTAssertThrowsError(try value.renameConnectionFolder("生产", to: "测试"))
        XCTAssertEqual(value, original)
        try value.renameConnectionFolder("生产", to: "客户/正式")
        XCTAssertEqual(value.connectionFolderColors, ["客户/正式": 0xE57373, "客户/正式/云": 0xFFB74D, "测试": 0x64B5F6])
        XCTAssertEqual(value.connections[0].group, "客户/正式/云/集群")
        XCTAssertEqual(value.tabColor(for: value.connections[0]), 0xFFB74D)
        try value.validate()
    }
    func testDeleteAndMoveRecomputeInheritanceWithoutOverwritingExplicitConnectionColor() throws {
        var value = try catalog()
        try value.setConnectionFolderColor(0xFFB74D, for: "生产/云")
        try value.removeConnectionFolder("生产/云")
        XCTAssertNil(value.connectionFolderColors["生产/云"])
        XCTAssertEqual(value.connections[0].group, "生产")
        XCTAssertEqual(value.tabColor(for: value.connections[0]), 0xE57373)
        try value.moveConnections([value.connections[0].id], to: "测试/新集群")
        XCTAssertEqual(value.tabColor(for: value.connections[0]), 0x64B5F6)
        value.connections[0].tabColorRGB = 0x81C784
        try value.moveConnections([value.connections[0].id], to: "生产")
        XCTAssertEqual(value.tabColor(for: value.connections[0]), 0x81C784)
    }
    func testLegacyCatalogAndArchiveWithoutColorsStillDecode() throws {
        let source = try catalog()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as? [String: Any])
        object.removeValue(forKey: "connectionFolderColors")
        let restored = try JSONDecoder().decode(Catalog.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertTrue(restored.connectionFolderColors.isEmpty); try restored.validate()
        var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: ConnectionArchive(catalog: source).encoded()) as? [String: Any])
        archive.removeValue(forKey: "folderColors")
        XCTAssertTrue(try ConnectionArchive.decode(JSONSerialization.data(withJSONObject: archive)).folderColors.isEmpty)
    }
    func testPartialArchiveKeepsRelevantAncestorsAndImportPreservesLocalColors() throws {
        let source = try catalog(), id = source.connections[0].id
        let archive = try ConnectionArchive.decode(ConnectionArchive(catalog: source, ids: [id]).encoded())
        XCTAssertEqual(archive.folderColors, ["生产": 0xE57373]); XCTAssertTrue(archive.folders.isEmpty)
        let imported = try archive.appending(to: Catalog())
        XCTAssertEqual(imported.connectionFolderColor(for: imported.connections[0].group), 0xE57373)
        var local = source; try local.setConnectionFolderColor(0x81C784, for: "生产")
        let combined = try archive.appending(to: local)
        XCTAssertEqual(combined.connectionFolderColors["生产"], 0x81C784)
        XCTAssertEqual(combined.connectionFolderColors["测试"], 0x64B5F6)
    }
    func testEmptyFolderColorsRoundTripAndInvalidColorsAreRejected() throws {
        var value = Catalog(); try value.addConnectionFolder("空目录/子目录")
        try value.setConnectionFolderColor(0xE57373, for: "空目录")
        let archive = try ConnectionArchive.decode(ConnectionArchive(catalog: value).encoded())
        XCTAssertEqual(try archive.appending(to: Catalog()).connectionFolderColors, value.connectionFolderColors)
        XCTAssertThrowsError(try value.setConnectionFolderColor(0x1000000, for: "空目录"))
        XCTAssertThrowsError(try value.setConnectionFolderColor(0xE57373, for: "不存在"))
        value.connectionFolderColors["不存在"] = 0xE57373; XCTAssertThrowsError(try value.validate())
        value.connectionFolderColors = ["空目录": 0x1000000]; XCTAssertThrowsError(try value.validate())
        value.connections = [ConnectionProfile(name: "legacy", host: "example.test", username: "demo", group: "a//b")]
        value.connectionFolderColors = ["a//b": 0xE57373]; XCTAssertThrowsError(try value.validate())
    }
}
