import XCTest
@testable import SessionCore

final class DownloadFinishTests: XCTestCase {
    private func receiver() throws -> (ZModemTransfer, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let engine = ZModemTransfer()
        engine.onEvent = { event in if case .offer = event { try? engine.acceptDownload(in: folder) } }
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        engine.consume(ZCodec.header(ZHeader(.file, format: .binary32)))
        engine.consume(ZCodec.packet(Array("file.bin\0".utf8) + Array("3 0\0".utf8), end: .ackEnd, format: .binary32))
        engine.consume(ZCodec.header(ZHeader(.data, format: .binary32)))
        engine.consume(ZCodec.packet([1, 2, 3], end: .end, format: .binary32))
        engine.consume(ZCodec.header(ZHeader(.eof, position: 3)))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("file.bin")), Data([1, 2, 3]))
        return (engine, folder)
    }
    func testStandardOOAtEverySplitPreservesShellOutput() throws {
        for split in 0...2 {
            let (engine, _) = try receiver()
            engine.consume(ZCodec.header(ZHeader(.fin)))
            var screen: [UInt8] = []; engine.onTerminal = { screen += $0 }
            let tail: [UInt8] = [79, 79]
            engine.consume(Array(tail.prefix(split))); engine.consume(Array(tail.dropFirst(split)) + Array("root# ".utf8))
            XCTAssertFalse(engine.isBusy); XCTAssertFalse(engine.hasFailed)
            XCTAssertEqual(screen, Array("root# ".utf8))
        }
    }
    func testAbsentOOWithShellPromptDoesNotDisconnectOrInjectKeys() throws {
        let (engine, _) = try receiver(); var failed = false, completed = 0, wire: [UInt8] = [], screen: [UInt8] = []
        engine.onEvent = { event in
            if case .failed = event { failed = true }
            if case .completed = event { completed += 1 }
        }
        engine.onTerminal = { screen += $0 }; engine.onWire = { wire += $0 }
        engine.consume(ZCodec.header(ZHeader(.fin)) + Array("\r\nroot@host# ".utf8))
        XCTAssertFalse(failed); XCTAssertFalse(engine.isBusy); XCTAssertEqual(completed, 1)
        XCTAssertEqual(screen, Array("root@host# ".utf8))
        XCTAssertEqual(wire, ZCodec.header(ZHeader(.fin))) // No injected Return/Ctrl-C/cancel sequence.
    }
    func testRepeatedZFINSplitAcrossReads() throws {
        let (engine, _) = try receiver(); var wire: [UInt8] = []
        engine.onWire = { wire += $0 }
        engine.consume(ZCodec.header(ZHeader(.fin)))
        for byte in ZCodec.header(ZHeader(.fin)) { engine.consume([byte]) }
        engine.consume([79]); engine.consume([79])
        XCTAssertFalse(engine.isBusy); XCTAssertFalse(engine.hasFailed)
        XCTAssertEqual(wire, ZCodec.header(ZHeader(.fin)) + ZCodec.header(ZHeader(.fin)))
    }
    func testAbsentOOWithoutOutputRestoresInputAfterBoundedGrace() throws {
        let (engine, _) = try receiver()
        engine.consume(ZCodec.header(ZHeader(.fin)))
        XCTAssertTrue(engine.isBusy)
        engine.tick(now: Date().addingTimeInterval(3))
        XCTAssertFalse(engine.isBusy); XCTAssertFalse(engine.hasFailed)
        var screen: [UInt8] = []; engine.onTerminal = { screen += $0 }
        engine.consume(Array("new prompt".utf8)); XCTAssertEqual(screen, Array("new prompt".utf8))
    }
    func testIncompleteOThenPromptIsNotLost() throws {
        let (engine, _) = try receiver(); var screen: [UInt8] = []
        engine.onTerminal = { screen += $0 }
        engine.consume(ZCodec.header(ZHeader(.fin)) + [79])
        engine.consume(Array("utput> ".utf8))
        XCTAssertFalse(engine.hasFailed); XCTAssertEqual(screen, Array("Output> ".utf8))
    }
    func testZFINBeforeFileFinishedStillFails() throws {
        let engine = ZModemTransfer()
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        engine.consume(ZCodec.header(ZHeader(.file, format: .binary32)))
        engine.consume(ZCodec.packet(Array("file\0".utf8) + Array("100 0\0".utf8), end: .ackEnd, format: .binary32))
        engine.consume(ZCodec.header(ZHeader(.fin)))
        XCTAssertTrue(engine.hasFailed)
    }
    func testCompletedFileWithoutZFINStillTimesOut() throws {
        let (engine, _) = try receiver()
        engine.tick(now: Date().addingTimeInterval(46))
        XCTAssertTrue(engine.hasFailed) // Compatibility relaxation is ONLY after a valid peer ZFIN.
    }
    func testPastePolicyHandlesNewlinesAndControls() throws {
        XCTAssertFalse(try TerminalPastePolicy.needsConfirmation("echo hello"))
        XCTAssertTrue(try TerminalPastePolicy.needsConfirmation("echo hello\r"))
        XCTAssertTrue(try TerminalPastePolicy.needsConfirmation("line1\nline2"))
        XCTAssertThrowsError(try TerminalPastePolicy.needsConfirmation("echo\u{1b}[31m"))
        XCTAssertThrowsError(try TerminalPastePolicy.needsConfirmation("secret\0"))
        XCTAssertThrowsError(try TerminalPastePolicy.needsConfirmation(String(repeating: "x", count: 65537)))
    }
}
