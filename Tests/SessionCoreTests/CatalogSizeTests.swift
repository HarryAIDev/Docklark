import Foundation
import XCTest
@testable import SessionCore

final class CatalogSizeTests: XCTestCase {
    func testPreflightDoesNotWriteAndAtomicReplacementHasPrivatePermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = CatalogFile(url: directory.appendingPathComponent("catalog.json"))
        _ = try file.encoded(Catalog())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        try file.save(Catalog())
        var next = Catalog(); next.commands = [QuickCommand(name: "fixture", text: "pwd")]
        try file.save(next)
        XCTAssertEqual(try file.load(), next)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["catalog.json"])
    }
    func testFailedAtomicReplacementCleansTemporaryFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = CatalogFile(url: directory.appendingPathComponent("catalog.json"))
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: true)
        let marker = file.url.appendingPathComponent("preserved")
        try Data("fixture".utf8).write(to: marker)
        XCTAssertThrowsError(try file.save(Catalog()))
        XCTAssertEqual(try Data(contentsOf: marker), Data("fixture".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["catalog.json"])
    }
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
