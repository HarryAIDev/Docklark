import XCTest
@testable import SessionCore

final class BatchFeatureTests: XCTestCase {
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func testCatalogRoundTripAndOrdering() throws {
        let folder = try temp(), file = CatalogFile(url: folder.appendingPathComponent("catalog.json"))
        var catalog = Catalog()
        catalog.connections = [ConnectionProfile(name: "堡垒机", host: "example.invalid", username: "test"),
                               ConnectionProfile(name: "开发", kind: .direct, host: "192.0.2.1", username: "test", group: "开发")]
        catalog.commands = [QuickCommand(name: "目录", text: "pwd"), QuickCommand(name: "用户", text: "whoami")]
        try file.save(catalog)
        XCTAssertEqual(try file.load(), catalog)
        let moved = Catalog.moved(catalog.commands, from: 0, by: 1)
        XCTAssertEqual(moved[0].text, "whoami")
        XCTAssertTrue(catalog.connections[0].matches("堡垒"))
        XCTAssertFalse(catalog.connections[0].matches("other"))
        let attrs = try FileManager.default.attributesOfItem(atPath: file.url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
    func testCatalogLockExcludesAnotherAppCopy() throws {
        let url = try temp().appendingPathComponent("catalog.lock")
        var first: CatalogLock? = try CatalogLock(url: url)
        try withExtendedLifetime(first) { XCTAssertThrowsError(try CatalogLock(url: url)) }
        first = nil
        XCTAssertNoThrow(try CatalogLock(url: url))
    }
    func testCancelDiscardsBinaryTailAndRemovesPartialDownload() throws {
        let folder = try temp(), engine = ZModemTransfer()
        engine.onEvent = { event in
            if case .offer = event { try? engine.acceptDownload(in: folder) }
        }
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        engine.consume(ZCodec.header(ZHeader(.file, format: .binary32)))
        engine.consume(ZCodec.packet(Array("partial.bin\0".utf8) + Array("100 0\0".utf8), end: .ackEnd, format: .binary32))
        engine.consume(ZCodec.header(ZHeader(.data, format: .binary32)))
        engine.consume(ZCodec.packet([1, 2, 3], end: .stream, format: .binary32))
        engine.cancel()
        XCTAssertTrue(engine.hasFailed)
        var output: [UInt8] = []; engine.onTerminal = { output += $0 }
        engine.consume(Array("tail must not become a command\r".utf8))
        XCTAssertTrue(output.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
    func testCorruptCatalogIsNotOverwritten() throws {
        let url = try temp().appendingPathComponent("catalog.json")
        let bytes = Data("not json".utf8); try bytes.write(to: url)
        XCTAssertThrowsError(try CatalogFile(url: url).load())
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    func testFutureSchemaAndDuplicateIDsRejected() throws {
        var catalog = Catalog(); catalog.schemaVersion = 2
        XCTAssertThrowsError(try catalog.validate())
        catalog.schemaVersion = 1
        let p = ConnectionProfile(name: "test", host: "example.invalid", username: "test")
        catalog.connections = [p, p]
        XCTAssertThrowsError(try catalog.validate())
    }
    func testNoEnterModeRejectsMultilineAndHiddenControlCharacters() {
        XCTAssertThrowsError(try QuickCommand(name: "t", text: "pwd\nwhoami", mode: .send).validate())
        XCTAssertThrowsError(try QuickCommand(name: "t", text: "pwd\u{1b}[31m").validate())
        XCTAssertNoThrow(try QuickCommand(name: "t", text: "pwd\nwhoami", mode: .execute).validate())
    }
    func testDangerousFlagAndModesPersist() throws {
        let command = QuickCommand(name: "危险", text: "echo test", mode: .execute, dangerous: true)
        XCTAssertEqual(try JSONDecoder().decode(QuickCommand.self, from: JSONEncoder().encode(command)), command)
    }
    func testNoPasswordFieldInProfiles() throws {
        let data = try JSONEncoder().encode(ConnectionProfile(name: "a", host: "example.invalid", username: "u"))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(obj["password"]); XCTAssertNil(obj["otp"]); XCTAssertNil(obj["passphrase"])
    }
    func testUnsafeNames() {
        for name in ["", ".", "..", "../x", "/etc/x", "a/b", "a\\b", "a\0b", "x\ny", "C:file", String(repeating: "x", count: 221)] {
            XCTAssertThrowsError(try SafeTransferName.validate(name), name)
        }
        XCTAssertNoThrow(try SafeTransferName.validate("中文 空格.bin"))
    }
    func testDownloadPublishesOnlyCompleteAndRenames() throws {
        let folder = try temp(), target = folder.appendingPathComponent("日志.txt")
        try Data("old".utf8).write(to: target)
        let sink = try DownloadFile(directory: folder, name: "日志.txt", size: 3)
        try sink.write(Array("new".utf8))
        let saved = try sink.finish()
        XCTAssertEqual(saved.lastPathComponent, "日志 (1).txt")
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: saved), Data("new".utf8))
    }
    func testDownloadCancelRemovesTemporaryFile() throws {
        let folder = try temp()
        let sink = try DownloadFile(directory: folder, name: "x", size: 8)
        try sink.write([1, 2]); sink.cancel()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
    func testDownloadRejectsOverflowAndTruncation() throws {
        let folder = try temp()
        let sink = try DownloadFile(directory: folder, name: "x", size: 1)
        XCTAssertThrowsError(try sink.write([1, 2])); XCTAssertThrowsError(try sink.finish())
        sink.cancel()
    }
    func testSymlinkDownloadDoesNotTouchVictim() throws {
        let folder = try temp(), victim = folder.appendingPathComponent("victim")
        try Data("safe".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("file"), withDestinationURL: victim)
        let sink = try DownloadFile(directory: folder, name: "file", size: 1)
        try sink.write([7]); let saved = try sink.finish()
        XCTAssertEqual(saved.lastPathComponent, "file (1)")
        XCTAssertEqual(try Data(contentsOf: victim), Data("safe".utf8))
    }
    func testUploadRejectsSymlinksAndDirectories() throws {
        let folder = try temp(), file = folder.appendingPathComponent("file")
        try Data([1]).write(to: file)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try UploadFile(url: link)); XCTAssertThrowsError(try UploadFile(url: folder))
    }
    func testUploadDetectsTruncation() throws {
        let file = try temp().appendingPathComponent("file")
        try Data([1, 2, 3]).write(to: file)
        let source = try UploadFile(url: file)
        let handle = try FileHandle(forWritingTo: file); try handle.truncate(atOffset: 1); try handle.close()
        XCTAssertThrowsError(try source.read(at: 0, count: 3))
    }
    func testCRCGoldenVectors() {
        XCTAssertEqual(ZCRC.crc16(Array("123456789".utf8)), 0x31c3)
        XCTAssertEqual(ZCRC.crc32(Array("123456789".utf8)), 0xcbf43926)
        XCTAssertEqual(ZCodec.header(ZHeader(.rqinit)), [42,42,24,66] + Array("00000000000000\r\n".utf8) + [17])
        XCTAssertEqual(ZCodec.header(ZHeader(.rinit, position: 0x23000000)), [42,42,24,66] + Array("0100000023be50\r\n".utf8) + [17])
    }
    func testHeadersAllFormatsAndSplitPoints() {
        for format in [ZFormat.hex, .binary16, .binary32] {
            let h = ZHeader(.data, position: 0x18ff1113, format: format), data = ZCodec.header(h)
            for size in 0..<data.count - (format == .hex ? 1 : 0) {
                if case .value = ZCodec.parseHeader(Array(data.prefix(size))) { XCTFail("premature header") }
            }
            if case let .value(parsed, _) = ZCodec.parseHeader(data) { XCTAssertEqual(parsed, h) }
            else { XCTFail("header not parsed") }
        }
    }
    func testPacketAllBytesAllEndMarkers() {
        let data = Array(UInt8.min...UInt8.max)
        for format in [ZFormat.binary16, .binary32] {
            for end in [ZEnd.end, .stream, .ackContinue, .ackEnd] {
                let wire = ZCodec.packet(data, end: end, format: format)
                if case let .value(parsed, used) = ZCodec.parsePacket(wire, format: format) {
                    XCTAssertEqual(parsed.bytes, data); XCTAssertEqual(parsed.end, end); XCTAssertEqual(used, wire.count)
                } else { XCTFail("packet not parsed") }
            }
        }
    }
    func testCorruptPacketRejected() {
        var wire = ZCodec.packet([42, 43, 44], end: .end, format: .binary32); wire[0] ^= 1
        if case .invalid = ZCodec.parsePacket(wire, format: .binary32) {} else { XCTFail("accepted corrupt packet") }
    }
    func testPassiveFalsePositiveReplaysBytes() {
        let engine = ZModemTransfer(); var terminal: [UInt8] = [], starts = 0
        engine.onTerminal = { terminal += $0 }
        engine.onEvent = { if case .started = $0 { starts += 1 } }
        let text = Array("abc **\u{18}B0100000023bad0\r\nend*".utf8)
        for byte in text { engine.consume([byte]) }
        engine.tick(now: Date().addingTimeInterval(1))
        XCTAssertEqual(terminal, text); XCTAssertEqual(starts, 0)
    }
    func testRejectZCommand() {
        let engine = ZModemTransfer(); var failed = false
        engine.onEvent = { if case .failed = $0 { failed = true } }
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        engine.consume(ZCodec.header(ZHeader(.command)))
        XCTAssertTrue(failed)
    }
    func testRejectTraversalBeforeCreatingAnything() {
        let engine = ZModemTransfer(); var offered = false
        engine.onEvent = { if case .offer = $0 { offered = true } }
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        engine.consume(ZCodec.header(ZHeader(.file, format: .binary32)))
        engine.consume(ZCodec.packet(Array("../bad\0".utf8) + Array("1 0\0".utf8), end: .ackEnd, format: .binary32))
        XCTAssertTrue(engine.hasFailed); XCTAssertFalse(offered)
    }
    func testTimeoutIsFailClosed() {
        let engine = ZModemTransfer()
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        engine.tick(now: Date().addingTimeInterval(46))
        XCTAssertTrue(engine.hasFailed)
        var terminal: [UInt8] = []; engine.onTerminal = { terminal += $0 }
        engine.consume(Array("rm -rf important\r".utf8))
        XCTAssertTrue(terminal.isEmpty)
    }
    func testNativePairBatchFullByteRangeAndZeroFile() throws {
        try runPair(fragment: 8192, sizes: [0, 1, 256, 131073, 1048576])
    }
    func testNativePairEveryByteSplit() throws { try runPair(fragment: 1, sizes: [0, 256, 2050]) }
    func testNativePairOddSplits() throws { try runPair(fragment: 7, sizes: [8193, 65537]) }
    private func runPair(fragment: Int, sizes: [Int]) throws {
        let sourceFolder = try temp(), destination = try temp()
        let urls = try sizes.enumerated().map { i, size -> URL in
            let url = sourceFolder.appendingPathComponent("文件 \(i).bin")
            try Data((0..<size).map { UInt8(truncatingIfNeeded: $0) }).write(to: url)
            return url
        }
        let sender = ZModemTransfer(), receiver = ZModemTransfer()
        var queue: [(Bool, [UInt8])] = [], sent = false, received = false
        sender.onWire = { queue.append((true, $0)) }
        receiver.onWire = { queue.append((false, $0)) }
        sender.onEvent = { event in
            if case .completed(let files, _) = event { XCTAssertEqual(files, sizes.count); sent = true }
            if case .failed(let message) = event { XCTFail("sender: \(message)") }
        }
        receiver.onEvent = { event in
            if case .offer = event {
                do { try receiver.acceptDownload(in: destination) }
                catch { XCTFail("file: \(error)") }
            }
            if case .completed(let files, _) = event { XCTAssertEqual(files, sizes.count); received = true }
            if case .failed(let message) = event { XCTFail("receiver: \(message)") }
        }
        try sender.prepareUpload(try urls.map { try UploadFile(url: $0) })
        receiver.consume(ZCodec.header(ZHeader(.rqinit)))
        var steps = 0
        while !queue.isEmpty && steps < 50000 {
            let (toReceiver, bytes) = queue.removeFirst(); steps += 1
            for i in stride(from: 0, to: bytes.count, by: fragment) {
                (toReceiver ? receiver : sender).consume(Array(bytes[i..<min(i + fragment, bytes.count)]))
            }
        }
        XCTAssertTrue(sent); XCTAssertTrue(received); XCTAssertLessThan(steps, 50000)
        for url in urls { XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: destination.appendingPathComponent(url.lastPathComponent))) }
    }
}
