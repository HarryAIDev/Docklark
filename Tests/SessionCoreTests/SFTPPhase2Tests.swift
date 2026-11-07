import Foundation
import XCTest
@testable import SessionCore

final class SFTPPhase2Tests: XCTestCase {
    func testTextBOMEncodingAndLineEndingsRoundTrip() throws {
        let text = "第一行\r\nsecond line\r\n"
        for (encoding, mark) in [(SFTPTextDocument.Encoding.utf8, Data([0xEF, 0xBB, 0xBF])), (.utf16LE, Data([0xFF, 0xFE])), (.utf16BE, Data([0xFE, 0xFF]))] {
            let data = mark + (try XCTUnwrap(text.data(using: encoding.stringEncoding)))
            let document = try XCTUnwrap(SFTPTextDocument.decode(data))
            XCTAssertEqual(document.encoding, encoding); XCTAssertEqual(document.text, text)
            XCTAssertEqual(document.lineEnding, "CRLF"); XCTAssertEqual(document.encode(text), data)
            let edited = "修改\r\n"
            XCTAssertTrue(try XCTUnwrap(document.encode(edited)).starts(with: mark))
        }
        let gb = try XCTUnwrap("中文日志\n".data(using: SFTPTextSnapshot.gb18030))
        let document = try XCTUnwrap(SFTPTextDocument.decode(gb, as: .gb18030))
        XCTAssertEqual(document.encode(document.text), gb)
        XCTAssertEqual(SFTPTextDocument.lineEnding(in: "a\r\nb\nc"), "Mixed")
        XCTAssertEqual(SFTPTextDocument.lineEnding(in: "a\rb\r"), "CR")
        XCTAssertNil(SFTPTextDocument.decode(Data([0, 0, 0, 0])))
    }
    private func source() throws -> (SFTPTestServer, SFTPClient) {
        let peer = SFTPTestServer()
        peer.nodes["/home/tree"] = .init(mode: 0o40750)
        peer.nodes["/home/tree/nested"] = .init(mode: 0o40755)
        peer.nodes["/home/tree/nested/中文.txt"] = .init(data: Data(String(repeating: "bounded bytes 中文\n", count: 10000).utf8), mode: 0o100640)
        peer.nodes["/home/tree/empty"] = .init(data: Data())
        return (peer, try SFTPClient(transport: peer))
    }
    private func target(_ token: SFTPCancellation = SFTPCancellation()) throws -> (SFTPTestServer, SFTPClient) {
        let peer = SFTPTestServer()
        let client = try SFTPClient(transport: peer, cancellation: token)
        client.cleanupFactory = { cancellation in try SFTPClient(transport: SFTPTestServer(store: peer.store), cancellation: cancellation) }
        return (peer, client)
    }
    func testCrossHostNestedBytesPermissionsAndNumberedConflict() throws {
        let (from, reader) = try source(); let (to, writer) = try target()
        defer { reader.close(); writer.close() }
        from.shortRead = true; from.shortReadSize = 2048; from.reverseReplies = true; to.reverseReplies = true
        to.nodes["/home/tree"] = .init(mode: 0o40700)
        to.nodes["/home/tree/original"] = .init(data: Data("existing".utf8))
        var last: SFTPProgress?
        let result = try SFTPCrossHostTransfer.copy(source: reader, destination: writer, path: .init("/home/tree"), to: .init("/home"), cancellation: SFTPCancellation()) { last = $0 }
        XCTAssertEqual(result.utf8, "/home/tree(1)")
        XCTAssertEqual(to.nodes["/home/tree/original"]?.data, Data("existing".utf8))
        XCTAssertEqual(to.nodes["/home/tree(1)/nested/中文.txt"]?.data, from.nodes["/home/tree/nested/中文.txt"]?.data)
        XCTAssertEqual(to.nodes["/home/tree(1)/nested/中文.txt"]?.mode, 0o100640)
        XCTAssertEqual(to.nodes["/home/tree(1)"]?.mode, 0o40750)
        XCTAssertEqual(last?.completedBytes, last?.totalBytes); XCTAssertEqual(last?.completedFiles, 2)
        XCTAssertFalse(to.nodes.keys.contains { $0.contains(".docklark-relay-") })
        XCTAssertGreaterThan(from.maximumOutstanding, 1)
    }
    func testCrossHostCancellationCleansOwnedStagingAndPreservesExistingFile() throws {
        let token = SFTPCancellation(); let (from, reader) = try source(); let (to, writer) = try target(token)
        defer { reader.close(); writer.close() }
        to.nodes["/home/keep"] = .init(data: Data("keep".utf8))
        to.onWrite = { token.cancel() }
        XCTAssertThrowsError(try SFTPCrossHostTransfer.copy(source: reader, destination: writer, path: .init("/home/tree"), to: .init("/home"), cancellation: token))
        XCTAssertEqual(to.nodes["/home/keep"]?.data, Data("keep".utf8))
        XCTAssertFalse(to.nodes.keys.contains { $0.contains(".docklark-relay-") || $0 == "/home/tree" })
        XCTAssertNotNil(from.nodes["/home/tree/nested/中文.txt"])
    }
    func testCrossHostRejectsSymlinksBeforeCreatingDestination() throws {
        let (from, reader) = try source(); let (to, writer) = try target()
        defer { reader.close(); writer.close() }
        from.nodes["/home/tree/link"] = .init(data: Data("/etc/shadow".utf8), mode: 0o120777)
        XCTAssertThrowsError(try SFTPCrossHostTransfer.copy(source: reader, destination: writer, path: .init("/home/tree"), to: .init("/home"), cancellation: SFTPCancellation()))
        XCTAssertFalse(to.types.contains(3)); XCTAssertFalse(to.types.contains(14))
    }
    func testCrossHostDetectsSourceChangeAndPreservesRawNames() throws {
        let (from, reader) = try source(); let (to, writer) = try target()
        defer { reader.close(); writer.close() }
        let path = try SFTPRemotePath("/home").appending(SFTPName(rawBytes: Data([0xFF, 0xFE, 0x61])))
        from.rawNodes[path] = .init(data: Data("raw data".utf8), mode: 0o100600)
        let result = try SFTPCrossHostTransfer.copy(source: reader, destination: writer, path: path, to: .init("/home"), cancellation: SFTPCancellation())
        XCTAssertEqual(result.rawBytes, path.rawBytes); XCTAssertEqual(to.rawNodes[result]?.data, Data("raw data".utf8))
        to.onWrite = { from.nodes["/home/tree/nested/中文.txt"]?.modified += 1 }
        XCTAssertThrowsError(try SFTPCrossHostTransfer.copy(source: reader, destination: writer, path: .init("/home/tree"), to: .init("/home"), cancellation: SFTPCancellation()))
        XCTAssertFalse(to.nodes.keys.contains { $0.contains(".docklark-relay-") })
    }
    func testNewFileIsExclusiveAndOpenHandleChangeIsRejected() throws {
        let peer = SFTPTestServer(); let client = try SFTPClient(transport: peer)
        defer { client.close() }
        try client.createEmptyFile(.init("/home/new.txt"))
        XCTAssertThrowsError(try client.createEmptyFile(.init("/home/new.txt")))
        peer.nodes["/home/new.txt"]?.data = Data("original".utf8)
        peer.before = { type in if type == 3 { peer.nodes["/home/new.txt"]?.data = Data("replacement".utf8) } }
        XCTAssertThrowsError(try client.readSmallFile(.init("/home/new.txt")))
    }
}
