import Foundation
import XCTest
@testable import SessionCore

final class WorkspaceBarLayoutTests: XCTestCase {
    private func profile(_ name: String, favorite: Bool = true) -> ConnectionProfile {
        ConnectionProfile(name: name, host: "example.invalid", username: "tester", favorite: favorite)
    }
    func testLegacyCatalogAndIndependentFavoriteOrderRoundTrip() throws {
        var catalog = Catalog(); catalog.connections = [profile("A"), profile("B", favorite: false), profile("C")]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(catalog)) as? [String: Any])
        json.removeValue(forKey: "favoriteOrder")
        var legacy = try JSONDecoder().decode(Catalog.self, from: JSONSerialization.data(withJSONObject: json))
        let original = legacy.connections, ids = legacy.orderedFavorites.map(\.id)
        XCTAssertEqual(ids, [original[0].id, original[2].id])
        XCTAssertTrue(legacy.reorderFavorites(ids.reversed(), expected: ids))
        XCTAssertEqual(legacy.connections, original)
        let restored = try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(restored.orderedFavorites.map(\.id), ids.reversed()); XCTAssertEqual(restored.schemaVersion, 1)
        try restored.validate()
    }
    func testFavoritesPruneDeletedUnfavoritedAndDuplicateIDsAndAppendNewFavorites() {
        var catalog = Catalog(); let a = profile("A"), b = profile("B"), c = profile("C", favorite: false)
        catalog.connections = [a, b, c]; catalog.favoriteOrder = [b.id, UUID(), b.id, a.id]
        catalog.retainFavoriteOrder(); XCTAssertEqual(catalog.favoriteOrder, [b.id, a.id])
        catalog.connections[0].favorite = false; catalog.connections[2].favorite = true
        catalog.retainFavoriteOrder(); XCTAssertEqual(catalog.favoriteOrder, [b.id, c.id])
        catalog.connections.removeAll { $0.id == b.id }
        catalog.connections[0].favorite = true; catalog.retainFavoriteOrder()
        XCTAssertEqual(catalog.favoriteOrder, [c.id, a.id])
    }
    func testGroupReorderKeepsOtherGroupsInTheirSlotsAndPreservesMetadata() {
        var catalog = Catalog()
        catalog.commands = [QuickCommand(name: "A1", group: "A", text: "pwd", mode: .execute, dangerous: true),
            QuickCommand(name: "B1", group: "B", text: "date"), QuickCommand(name: "A2", group: "A", text: "ls"),
            QuickCommand(name: "B2", group: "B", text: "whoami"), QuickCommand(name: "A3", group: "A", text: "echo A")]
        let original = catalog.commands, group = original.filter { $0.group == "A" }.map(\.id)
        XCTAssertTrue(catalog.reorderCommands([group[2], group[0], group[1]], in: "A", expected: group))
        XCTAssertEqual(catalog.commands, [original[4], original[1], original[0], original[3], original[2]])
        let all = catalog.commands.map(\.id)
        XCTAssertTrue(catalog.reorderCommands(all.reversed(), in: nil, expected: all))
        XCTAssertEqual(catalog.commands.map(\.id), all.reversed())
    }
    func testStaleDuplicateOrMissingReorderDoesNotMutate() {
        var catalog = Catalog(); catalog.connections = [profile("A"), profile("B")]
        catalog.commands = [QuickCommand(name: "A", text: "pwd"), QuickCommand(name: "B", text: "ls")]
        let old = catalog, favorites = catalog.orderedFavorites.map(\.id), commands = catalog.commands.map(\.id)
        XCTAssertFalse(catalog.reorderFavorites([favorites[0], favorites[0]], expected: favorites))
        XCTAssertFalse(catalog.reorderFavorites(favorites.reversed(), expected: favorites.reversed()))
        XCTAssertFalse(catalog.reorderCommands([commands[0]], in: nil, expected: commands))
        XCTAssertFalse(catalog.reorderCommands(commands.reversed(), in: "missing", expected: commands))
        XCTAssertEqual(catalog, old)
    }
    func testInsertionHandlesBothDirectionsEndsAndNoOp() {
        let ids = (0..<4).map { _ in UUID() }
        XCTAssertEqual(Catalog.inserting(ids[0], in: ids, at: 4), [ids[1], ids[2], ids[3], ids[0]])
        XCTAssertEqual(Catalog.inserting(ids[3], in: ids, at: 0), [ids[3], ids[0], ids[1], ids[2]])
        XCTAssertEqual(Catalog.inserting(ids[1], in: ids, at: 1), ids)
        XCTAssertEqual(Catalog.inserting(ids[1], in: ids, at: 2), ids)
        XCTAssertEqual(Catalog.inserting(UUID(), in: ids, at: 0), ids)
    }
    func testDockLayoutRoundTripAndSameEdgeOrder() throws {
        var layout = WorkspaceBarLayout()
        XCTAssertEqual(layout.top, [.favorites]); XCTAssertEqual(layout.bottom, [.quickCommands])
        for edge in WorkspaceBarEdge.allCases {
            layout.move(.favorites, to: edge, at: 0); layout.move(.quickCommands, to: edge, at: 1)
            XCTAssertTrue(layout.isValid); XCTAssertEqual(layout[edge], [.favorites, .quickCommands])
            layout.move(.quickCommands, to: edge, at: 0)
            XCTAssertEqual(layout[edge], [.quickCommands, .favorites])
            XCTAssertEqual(try JSONDecoder().decode(WorkspaceBarLayout.self, from: JSONEncoder().encode(layout)), layout)
        }
        layout.top.append(.favorites); XCTAssertFalse(layout.isValid)
    }
}
