import Foundation
import XCTest

@testable import SessionCore

final class SFTPTextEditingTests: XCTestCase {
    private func peer(atomic: Bool = true) throws -> (SFTPTestServer, SFTPClient) {
        let peer = SFTPTestServer()
        peer.atomicRename = atomic
        peer.nodes["/home/config"] = .init(data: Data("original".utf8), mode: 0o100640)
        return (peer, try SFTPClient(transport: peer))
    }
    func testAtomicSavePreservesPermissionsAndRemovesStagingFile() throws {
        let (peer, client) = try peer()
        defer { client.close() }
        let original = try client.readSmallFile(.init("/home/config"))
        XCTAssertTrue(original.atomicSave)
        let saved = try client.saveSmallFile(original, data: Data("updated".utf8))
        XCTAssertEqual(saved.data, Data("updated".utf8))
        XCTAssertEqual(peer.nodes["/home/config"]?.mode, 0o100640)
        XCTAssertFalse(peer.nodes.keys.contains { $0.contains(".docklark-edit-") })
        XCTAssertTrue(peer.types.contains(200))
    }
    func testChangedRemoteFileIsNotOverwritten() throws {
        let (peer, client) = try peer()
        defer { client.close() }
        let original = try client.readSmallFile(.init("/home/config"))
        peer.nodes["/home/config"]?.data = Data("external".utf8)  // Same size and mtime; bytes must also be checked.
        XCTAssertThrowsError(try client.saveSmallFile(original, data: Data("new".utf8)))
        XCTAssertEqual(peer.nodes["/home/config"]?.data, Data("external".utf8))
        XCTAssertFalse(peer.types.contains(200))
    }
    func testConflictDuringUploadCleansStagingWithoutReplacingOriginal() throws {
        let (peer, client) = try peer()
        defer { client.close() }
        let original = try client.readSmallFile(.init("/home/config"))
        peer.onWrite = { [weak peer] in peer?.nodes["/home/config"]?.data = Data("external".utf8) }
        XCTAssertThrowsError(try client.saveSmallFile(original, data: Data("new".utf8)))
        XCTAssertEqual(peer.nodes["/home/config"]?.data, Data("external".utf8))
        XCTAssertFalse(peer.nodes.keys.contains { $0.contains(".docklark-edit-") })
    }
    func testServerWithoutAtomicReplaceRequiresSaveAs() throws {
        let (peer, client) = try peer(atomic: false)
        defer { client.close() }
        let original = try client.readSmallFile(.init("/home/config"))
        XCTAssertFalse(original.atomicSave)
        XCTAssertThrowsError(try client.saveSmallFile(original, data: Data("new".utf8)))
        let saved = try client.saveSmallFile(original, data: Data("copy".utf8), saveAs: .init("/home/config.copy"))
        XCTAssertEqual(saved.data, Data("copy".utf8))
        XCTAssertEqual(peer.nodes["/home/config"]?.data, original.data)
        XCTAssertThrowsError(
            try client.saveSmallFile(original, data: Data("overwrite".utf8), saveAs: .init("/home/config.copy")))
    }
    func testShortReadsLimitAndSymbolicLinkAreHandled() throws {
        let (peer, client) = try peer()
        defer { client.close() }
        peer.shortRead = true
        XCTAssertEqual(try client.readSmallFile(.init("/home/config")).data, Data("original".utf8))
        XCTAssertThrowsError(try client.readSmallFile(.init("/home/config"), maximumBytes: 2))
        peer.nodes["/home/link"] = .init(data: Data("config".utf8), mode: 0o120777)
        XCTAssertThrowsError(try client.readSmallFile(.init("/home/link")))
    }
    func testCancellationNeverReplacesOriginal() throws {
        let peer = SFTPTestServer()
        peer.atomicRename = true
        peer.nodes["/home/config"] = .init(data: Data("original".utf8))
        let cancellation = SFTPCancellation()
        let client = try SFTPClient(transport: peer, cancellation: cancellation)
        defer { client.close() }
        let original = try client.readSmallFile(.init("/home/config"))
        peer.onWrite = { cancellation.cancel() }
        XCTAssertThrowsError(try client.saveSmallFile(original, data: Data("updated".utf8)))
        XCTAssertEqual(peer.nodes["/home/config"]?.data, original.data)
        XCTAssertFalse(peer.types.contains(200))
    }
    func testAtomicEditingPreservesNonUTF8RemotePathBytes() throws {
        let (peer, client) = try peer()
        defer { client.close() }
        let path = try SFTPRemotePath("/home").appending(SFTPName(rawBytes: Data([0xFF, 0xFE, 0x61])))
        peer.rawNodes[path] = .init(data: Data("original".utf8), mode: 0o100640)
        let snapshot = try client.readSmallFile(path)
        XCTAssertNil(snapshot.path.utf8)
        let saved = try client.saveSmallFile(snapshot, data: Data("updated".utf8))
        XCTAssertEqual(saved.path.rawBytes, path.rawBytes)
        XCTAssertEqual(peer.rawNodes[path]?.data, Data("updated".utf8))
    }
    func testProtocolPreservesNumericOwners() throws {
        let bytes = SFTPWire.uint32(6) + SFTPWire.uint32(1000) + SFTPWire.uint32(2000) + SFTPWire.uint32(0o100640)
        var reader = SFTPReader(bytes)
        let attrs = try reader.attributes()
        XCTAssertEqual(attrs.uid, 1000)
        XCTAssertEqual(attrs.gid, 2000)
        XCTAssertEqual(attrs.permissions, 0o100640)
    }
}
