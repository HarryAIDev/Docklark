import Foundation
import XCTest
@testable import SessionCore

final class CatalogSizeTests: XCTestCase {
    func testOversizedSavePreservesReadableExistingCatalog() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = CatalogFile(url: directory.appendingPathComponent("catalog.json"))
        var original = Catalog()
        original.commands = [QuickCommand(name: "查看目录", text: "pwd")]
        try file.save(original)
        let before = try Data(contentsOf: file.url)
        var oversized = original
        let text = String(repeating: "x", count: 65_536)
        oversized.commands = (0..<129).map { QuickCommand(name: "命令 \($0)", text: text) }
        try oversized.validate() // Each item is valid; only the serialized catalog is too large.
        XCTAssertThrowsError(try file.save(oversized))
        XCTAssertEqual(try Data(contentsOf: file.url), before)
        XCTAssertEqual(try file.load(), original)
    }
}
