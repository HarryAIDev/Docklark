import Foundation
import XCTest
@testable import SessionCore

final class SFTPByteNameTests: XCTestCase {
    private let observed = SFTPName(rawBytes: Data([0x41, 0xC5, 0xA4, 0xB3, 0x31, 0x7D]))
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-byte-names-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    func testObservedNameListsWithoutDiscardingOtherEntries() throws {
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        let path = try SFTPRemotePath("/home").appending(observed)
        peer.rawNodes[path] = .init(data: Data([1, 2]))
        peer.rawNodes["/home/normal.txt"] = .init(data: Data([3]))
        let listing = try client.listDirectory(".")
        XCTAssertEqual(Set(listing.entries.map(\.rawName)), [observed, "normal.txt"])
        XCTAssertEqual(observed.display, "AŤ\\xB31}")
        XCTAssertEqual(observed.localName, "AŤ%B31}")
        XCTAssertEqual(try client.attributes(path).size, 2)
        XCTAssertTrue(peer.handles.isEmpty)
    }
    func testMixedAndLeadingTrailingInvalidBytesRemainDistinct() throws {
        let names = [Data([0xFF, 0x61]), Data([0x61, 0xFF]), Data([0xC0, 0xAF]),
                     Data([0xED, 0xA0, 0x80]), Data([0xF4, 0x90, 0x80, 0x80]), Data("é".utf8), Data("e\u{301}".utf8)]
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        for (i, name) in names.enumerated() { peer.rawNodes[try SFTPRemotePath("/home").appending(SFTPName(rawBytes: name))] = .init(data: Data([UInt8(i)])) }
        let entries = try client.listDirectory(".").entries
        XCTAssertEqual(Set(entries.map { $0.rawName.rawBytes }), Set(names))
        XCTAssertNotEqual(SFTPName("é"), SFTPName("e\u{301}"))
        for entry in entries { XCTAssertEqual(try client.attributes(SFTPRemotePath("/home").appending(entry.rawName)).size, 1) }
    }
    func testRawParentSupportsUploadDownloadRenameAndDelete() throws {
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer), local = try temporary()
        let folder = try SFTPRemotePath("/home").appending(observed)
        try client.makeDirectory(folder)
        XCTAssertEqual(try client.realPath(folder), folder)
        let source = local.appendingPathComponent("中文.txt"), bytes = Data([8, 9, 10])
        try bytes.write(to: source); try client.upload(source, to: folder)
        let uploaded = try folder.appending("中文.txt"), rawFile = try folder.appending(SFTPName(rawBytes: Data([0xFF])))
        try client.rename(uploaded, to: rawFile)
        XCTAssertNil(peer.rawNodes[uploaded]); XCTAssertEqual(peer.rawNodes[rawFile]?.data, bytes)
        try client.download(rawFile, to: local)
        XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent("%FF")), bytes)
        XCTAssertEqual(client.nameConversions.last?.source, rawFile)
        try client.remove(rawFile, isDirectory: false); try client.remove(folder, isDirectory: true)
        XCTAssertNil(peer.rawNodes[folder]); XCTAssertTrue(peer.handles.isEmpty)
    }
    func testRecursiveDownloadKeepsSourceIdentitiesAndConvertedDirectories() throws {
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer), local = try temporary()
        let root = try SFTPRemotePath("/home").appending(observed)
        peer.rawNodes[root] = .init(mode: 0o40700)
        let empty = try root.appending(SFTPName(rawBytes: Data([0xFF])))
        peer.rawNodes[empty] = .init(mode: 0o40700)
        let names: [SFTPName] = ["é", "e\u{301}", "A.txt", "a.txt", ".hidden", SFTPName(rawBytes: Data([0xFE])), "%FE"]
        for (i, name) in names.enumerated() { peer.rawNodes[try root.appending(name)] = .init(data: Data([UInt8(i)])) }
        try client.download(root, to: local)
        let output = local.appendingPathComponent(observed.localName)
        let files = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != "%FF" }
        XCTAssertEqual(files.count, names.count)
        XCTAssertEqual(Set(try files.map { try Data(contentsOf: $0) }), Set(names.indices.map { Data([UInt8($0)]) }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("%FF").path))
        XCTAssertEqual(Set(client.nameConversions.map(\.source)).count, client.nameConversions.count)
    }
    func testConvertedNameEscapesPercentAndTruncatesWithoutBreakingTokens() throws {
        let name = SFTPName(rawBytes: Data("%中文".utf8) + Data([0xFF]))
        XCTAssertEqual(name.localName, "%25中文%FF")
        let long = SFTPName(rawBytes: Data(repeating: 0xFF, count: 248) + Data(".tar.gz".utf8))
        for attempt in [0, 1, 19999] {
            let result = try SFTPCopyName.candidate(long.localName, directory: false, attempt: attempt, converted: true)
            XCTAssertLessThanOrEqual(result.utf8.count, 255); XCTAssertTrue(result.hasSuffix(".tar.gz"))
            let prefix = result.components(separatedBy: "(").first!.components(separatedBy: ".").first!
            XCTAssertEqual(prefix.count % 3, 0)
        }
        XCTAssertEqual(SFTPName("100%.txt").localName, "100%.txt")
    }
    func testEscapedDisplayTextIsNeverUsedAsTheMutationPath() throws {
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        let raw = try SFTPRemotePath("/home").appending(observed)
        let literal = try SFTPRemotePath("/home").appending(observed.display)
        peer.rawNodes[raw] = .init(data: Data([1])); peer.rawNodes[literal] = .init(data: Data([2]))
        try client.rename(raw, to: "/home/renamed")
        XCTAssertEqual(peer.rawNodes[literal]?.data, Data([2]))
        XCTAssertNil(peer.rawNodes[raw]); XCTAssertEqual(peer.rawNodes["/home/renamed"]?.data, Data([1]))
        try client.remove(literal, isDirectory: false)
        XCTAssertNil(peer.rawNodes[literal]); XCTAssertNotNil(peer.rawNodes["/home/renamed"])
    }
    func testMaximumByteNameDownloadsRepeatedlyWithoutOverwriting() throws {
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer), local = try temporary()
        let name = SFTPName(rawBytes: Data(repeating: 0xFF, count: 248) + Data(".tar.gz".utf8))
        let path = try SFTPRemotePath("/home").appending(name), bytes = Data([3, 1, 4])
        peer.rawNodes[path] = .init(data: bytes)
        for _ in 0..<3 { try client.download(path, to: local) }
        let files = try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 3); XCTAssertEqual(client.nameConversions.count, 3)
        for file in files {
            XCTAssertLessThanOrEqual(file.lastPathComponent.utf8.count, 255)
            XCTAssertTrue(file.lastPathComponent.hasSuffix(".tar.gz"))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        XCTAssertEqual(Set(client.nameConversions.map { URL(fileURLWithPath: $0.destination).resolvingSymlinksInPath().path }),
                       Set(files.map { $0.resolvingSymlinksInPath().path }))
    }
    func testPublishRaceReportsFinalConvertedDestinationAndPreservesExistingFile() throws {
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer), local = try temporary()
        let path = try SFTPRemotePath("/home").appending(observed), original = local.appendingPathComponent(observed.localName)
        peer.rawNodes[path] = .init(data: Data([1, 2, 3]))
        peer.before = { type in if type == 5 { try Data([9]).write(to: original) } }
        try client.download(path, to: local)
        XCTAssertEqual(try Data(contentsOf: original), Data([9]))
        let converted = try XCTUnwrap(client.nameConversions.last)
        XCTAssertNotEqual(converted.destination, original.path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: converted.destination)), Data([1, 2, 3]))
        XCTAssertEqual(converted.source.rawBytes, path.rawBytes)
    }
    func testRawUploadCancellationCleansOnlyItsStagingFile() throws {
        let peer = SFTPTestServer(), token = SFTPCancellation(), local = try temporary()
        let client = try SFTPClient(transport: peer, cancellation: token)
        let root = try SFTPRemotePath("/home").appending(observed)
        peer.rawNodes[root] = .init(mode: 0o40700)
        let source = local.appendingPathComponent("cancel.bin"); try Data(repeating: 1, count: 70_000).write(to: source)
        // The production client uses an independent cleanup token/channel.
        client.cleanupFactory = { try SFTPClient(transport: SFTPTestServer(store: peer.store), cancellation: $0) }
        peer.onWrite = { token.cancel() }
        XCTAssertThrowsError(try client.upload(source, to: root)) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
        XCTAssertTrue(client.temporaryFileIssues.isEmpty)
        XCTAssertFalse(peer.rawNodes.keys.contains { $0 != root && root.contains($0) })
    }
    func testUnsafeNamesMalformedFramesAndDuplicateRawNamesStillFail() throws {
        for data in [Data([0]), Data("a/b".utf8), Data(), Data(repeating: 97, count: 256)] {
            let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
            peer.transform = { packet in
                guard packet.first == 104, peer.types.last == 12 else { return packet }
                return Data(packet.prefix(5)) + SFTPWire.uint32(1) + SFTPWire.string(data) + SFTPWire.string("") + SFTPWire.uint32(0)
            }
            XCTAssertThrowsError(try client.listDirectory(".")); XCTAssertTrue(peer.handles.isEmpty)
        }
        for truncated in [false, true] {
            let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
            peer.transform = { packet in
                guard packet.first == 104, peer.types.last == 12 else { return packet }
                let entry = SFTPWire.string(self.observed.rawBytes) + SFTPWire.string("") + SFTPWire.uint32(0)
                let response = Data(packet.prefix(5)) + SFTPWire.uint32(2) + entry + entry
                return truncated ? Data(response.dropLast()) : response
            }
            XCTAssertThrowsError(try client.listDirectory(".")) { XCTAssertEqual($0 as? SFTPError, .invalidPacket) }
        }
    }
    private final class Events: @unchecked Sendable {
        let lock = NSLock()
        var conversions: [SFTPNameConversion] = []
        var result: Result<Void, SFTPError>?
        var maximum = 0
    }
    func testDiagnosticsRecordCountsAndParseStageWithoutNamesOrPaths() throws {
        let root = try temporary(), logger = RuntimeLog.shared
        try logger.start(directory: root); defer { logger.stop() }
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        defer { client.close() }
        let name = SFTPName(rawBytes: Data("private-name-".utf8) + Data([0xFF]))
        peer.rawNodes[try SFTPRemotePath("/home").appending(name)] = .init()
        _ = try client.listDirectory(".")
        peer.transform = { packet in
            guard packet.first == 104, peer.types.last == 12 else { return packet }
            return Data(packet.prefix(5)) + SFTPWire.uint32(1) + SFTPWire.string(name.rawBytes) + SFTPWire.string("") + SFTPWire.uint32(0x10)
        }
        XCTAssertThrowsError(try client.listDirectory("."))
        let log = String(decoding: try logger.snapshot(), as: UTF8.self)
        XCTAssertTrue(log.contains("non_utf8_names")); XCTAssertTrue(log.contains("read_directory_entries"))
        XCTAssertTrue(log.contains("malformed_response"))
        XCTAssertFalse(log.contains("private-name")); XCTAssertFalse(log.contains("/home")); XCTAssertFalse(log.contains(name.hex))
    }
    func testConcurrentRawTreeDownloadsKeepEveryCollisionAndReportConversions() throws {
        let peer = SFTPTestServer(), local = try temporary(), events = Events()
        peer.rawNodes["/home/tree"] = .init(mode: 0o40700)
        for i in 0..<8 {
            let name = SFTPName(rawBytes: Data([0xFF, UInt8(65 + i)]))
            peer.rawNodes[try SFTPRemotePath("/home/tree").appending(name)] = .init(data: Data(repeating: UInt8(i), count: 70_000))
            peer.rawNodes[try SFTPRemotePath("/home/tree").appending(name.localName)] = .init(data: Data(repeating: UInt8(i + 8), count: 70_000))
        }
        let done = expectation(description: "raw tree complete")
        let scheduler = SFTPTransferScheduler(maxConcurrentFiles: 3, factory: { [store = peer.store] token in
            let transport = SFTPTestServer(store: store)
            transport.before = { type in if type == 5 { Thread.sleep(forTimeInterval: 0.01) } }
            return try SFTPClient(transport: transport, cancellation: token)
        }, onEvent: { event in
            events.lock.withLock {
                switch event {
                case .nameConverted(_, let value): events.conversions.append(value)
                case .activity(let activity): events.maximum = max(events.maximum, activity.activeFiles)
                case .finished(_, let result): events.result = result; done.fulfill()
                default: break
                }
            }
        })
        defer { scheduler.shutdown() }
        scheduler.enqueue(id: UUID(), request: .download("/home/tree", local), cancellation: SFTPCancellation())
        wait(for: [done], timeout: 10)
        try events.lock.withLock {
            try XCTUnwrap(events.result).get()
            XCTAssertEqual(events.conversions.count, 8); XCTAssertEqual(events.maximum, 3)
            for value in events.conversions {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: value.destination)), peer.rawNodes[value.source]?.data)
            }
        }
        let output = try FileManager.default.contentsOfDirectory(at: local.appendingPathComponent("tree"), includingPropertiesForKeys: nil)
        XCTAssertEqual(output.count, 16)
        XCTAssertEqual(Set(try output.map { try Data(contentsOf: $0).first! }), Set((0..<16).map { UInt8($0) }))
    }
}
