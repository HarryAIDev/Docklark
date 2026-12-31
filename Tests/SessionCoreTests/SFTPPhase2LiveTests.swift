#if os(macOS)
import Foundation
import CoreGraphics
import XCTest
@testable import SessionCore

final class SFTPPhase2LiveTests: XCTestCase {
    private func settings() throws -> [String: String] {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_PHASE2_LIVE"] == "1", "Explicit live SFTP acceptance")
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["DOCKLARK_PHASE2_FIXTURE"])
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
    private func client(_ socket: String, host: String, username: String) throws -> SFTPClient {
        let stem = URL(fileURLWithPath: socket).deletingLastPathComponent().lastPathComponent.replacingOccurrences(of: "docklark-", with: "")
        let formatted = [stem.prefix(8), stem.dropFirst(8).prefix(4), stem.dropFirst(12).prefix(4), stem.dropFirst(16).prefix(4), stem.dropFirst(20)].map(String.init).joined(separator: "-")
        let endpoint = try SFTPEndpoint(generation: XCTUnwrap(UUID(uuidString: formatted)), socketPath: socket, host: host, port: 22, username: username)
        return try SFTPClient(endpoint: endpoint, cancellation: SFTPCancellation())
    }
    private func write(_ client: SFTPClient, path: SFTPRemotePath, data: Data) throws {
        try client.createEmptyFile(path)
        _ = try client.saveSmallFile(client.readSmallFile(path), data: data)
    }
    func testRelayFixtureArchivesBetweenRealHosts() throws {
        let settings = try settings(), root = try XCTUnwrap(settings["root"])
        let source = try client(XCTUnwrap(settings["sourceSocket"]), host: XCTUnwrap(settings["sourceHost"]), username: XCTUnwrap(settings["sourceUsername"]))
        let target = try client(XCTUnwrap(settings["targetSocket"]), host: XCTUnwrap(settings["targetHost"]), username: XCTUnwrap(settings["targetUsername"]))
        defer { source.close(); target.close() }
        try target.makeDirectory(root)
        try write(target, path: SFTPRemotePath(root + "/.docklark-owned"), data: Data(try XCTUnwrap(settings["nonce"]).utf8))
        let started = Date()
        var last: SFTPProgress?
        let path = try SFTPCrossHostTransfer.copy(source: source, destination: target, path: SFTPRemotePath(root + "/exports"), to: SFTPRemotePath(root), cancellation: SFTPCancellation()) { last = $0 }
        XCTAssertEqual(path.utf8, root + "/exports")
        XCTAssertEqual(last?.completedBytes, 27815936); XCTAssertEqual(last?.completedFiles, 2)
        XCTAssertEqual(try source.attributes(root + "/exports/registry.tar").size, try target.attributes(root + "/exports/registry.tar").size)
        print("LIVE_PHASE2_RELAY_PASS bytes=\(last!.completedBytes) elapsed=\(Date().timeIntervalSince(started))")
    }
    func testPrepareAndEditPreviewFixturesOnTwoUbuntuVersions() throws {
        let settings = try settings(), root = try XCTUnwrap(settings["root"])
        let pairs = try ["source", "user"].map { prefix in
            (try XCTUnwrap(settings[prefix + "Socket"]),
             try XCTUnwrap(settings[prefix + "Host"]),
             try XCTUnwrap(settings[prefix + "Username"]))
        }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l1sAAAAASUVORK5CYII="))
        let pdf = NSMutableData()
        var media = CGRect(x: 0, y: 0, width: 200, height: 200)
        let consumer = try XCTUnwrap(CGDataConsumer(data: pdf as CFMutableData))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &media, nil))
        context.beginPDFPage(nil); context.setFillColor(CGColor(gray: 0.5, alpha: 1)); context.fill(CGRect(x: 20, y: 20, width: 100, height: 100)); context.endPDFPage(); context.closePDF()
        for (socket, host, user) in pairs {
            let client = try client(socket, host: host, username: user); defer { client.close() }
            if user != "root" {
                try client.makeDirectory(root)
                try write(client, path: SFTPRemotePath(root + "/.docklark-owned"), data: Data(try XCTUnwrap(settings["nonce"]).utf8))
            }
            try client.makeDirectory(root + "/files")
            let fixtures: [(String, Data)] = [
                ("note-crlf.txt", Data([0xEF, 0xBB, 0xBF]) + Data("Docklark 中文\r\noriginal\r\n".utf8)),
                ("utf16.txt", Data([0xFF, 0xFE]) + (try XCTUnwrap("UTF16 中文\r\n".data(using: .utf16LittleEndian)))),
                ("pixel.png", png), ("sample.pdf", pdf as Data), ("binary.dat", Data([0, 1, 2, 0, 3]))]
            for (name, data) in fixtures {
                let path = SFTPRemotePath(root + "/files/" + name)
                try write(client, path: path, data: data)
                XCTAssertEqual(try client.readSmallFile(path).data, data)
            }
            let path = SFTPRemotePath(root + "/files/note-crlf.txt")
            let snapshot = try client.readSmallFile(path)
            let document = try XCTUnwrap(SFTPTextDocument.decode(snapshot.data))
            let edited = try XCTUnwrap(document.encode("Docklark 中文\r\nupdated\r\n"))
            let saved = try client.saveSmallFile(snapshot, data: edited)
            XCTAssertEqual(saved.data, edited)
            XCTAssertThrowsError(try client.saveSmallFile(snapshot, data: Data("stale".utf8)))
            print("LIVE_PHASE2_EDIT_PASS host=\(host) encoding=BOM_UTF8_CRLF conflict=preserved")
        }
    }
}
#endif
