import Foundation
import XCTest
@testable import SessionCore

final class TransferRecoveryTests: XCTestCase {
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func feed(_ engine: ZModemTransfer, _ bytes: [UInt8], fragment: Int = 8192) {
        for start in stride(from: 0, to: bytes.count, by: fragment) {
            engine.consume(Array(bytes[start..<min(start + fragment, bytes.count)]))
        }
    }
    private func receiver(_ directory: URL, size: Int, format: ZFormat = .binary32) -> ZModemTransfer {
        let engine = ZModemTransfer()
        engine.onEvent = { event in
            if case .offer = event {
                do { try engine.acceptDownload(in: directory) }
                catch { XCTFail("\(error)") }
            }
        }
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        engine.consume(ZCodec.header(ZHeader(.file, format: format)) +
            ZCodec.packet(Array("data.bin\0\(size) 0\0".utf8), end: .ackEnd, format: format))
        engine.consume(ZCodec.header(ZHeader(.data, format: format)))
        return engine
    }
    private func finish(_ engine: ZModemTransfer, size: Int) {
        engine.consume(ZCodec.header(ZHeader(.eof, position: UInt32(size))))
        engine.consume(ZCodec.header(ZHeader(.fin)) + [79, 79])
    }
    private func withFlow(_ bytes: [UInt8]) -> [UInt8] {
        bytes.flatMap { $0 == 24 ? [24, 17, 147] : [$0] }
    }
    func testCRCTablesMatchIndependentBitwiseReference() {
        var state: UInt32 = 0x12345678
        var bytes: [UInt8] = []
        for _ in 0..<10_000 { state = state &* 1664525 &+ 1013904223; bytes.append(UInt8(truncatingIfNeeded: state >> 16)) }
        var c16: UInt16 = 0, c32: UInt32 = .max
        for byte in bytes {
            c16 ^= UInt16(byte) << 8; c32 ^= UInt32(byte)
            for _ in 0..<8 {
                c16 = c16 & 0x8000 != 0 ? (c16 &<< 1) ^ 0x1021 : c16 &<< 1
                c32 = c32 & 1 != 0 ? (c32 >> 1) ^ 0xedb88320 : c32 >> 1
            }
        }
        XCTAssertEqual(ZCRC.crc16(bytes), c16); XCTAssertEqual(ZCRC.crc32(bytes), ~c32)
        XCTAssertEqual(ZCRC.crc16(Array("123456789".utf8)), 0x31c3)
        XCTAssertEqual(ZCRC.crc32(Array("123456789".utf8)), 0xcbf43926)
    }
    func testFlowControlsInsideEscapesIncludingChecksumAndHeaders() {
        let bytes = Array(UInt8.min...UInt8.max)
        for format in [ZFormat.binary16, .binary32] {
            for end in [ZEnd.end, .stream, .ackContinue, .ackEnd] {
                let wire = withFlow(ZCodec.packet(bytes, end: end, format: format))
                for split in 0..<wire.count {
                    if case .value = ZCodec.parsePacketDetailed(Array(wire.prefix(split)), format: format) {
                        XCTFail("premature packet at \(split)")
                    }
                }
                guard case let .value(decoded, parsedEnd, used) = ZCodec.parsePacketDetailed(wire, format: format) else {
                    XCTFail("flow inside escaped data/CRC was rejected"); continue
                }
                XCTAssertEqual(decoded, bytes); XCTAssertEqual(parsedEnd, end); XCTAssertEqual(used, wire.count)
            }
            let header = ZHeader(.data, position: 0x18131100, format: format)
            let wire = withFlow(ZCodec.header(header))
            guard case let .value(parsed, used) = ZCodec.parseHeader(wire) else { XCTFail("header flow"); continue }
            XCTAssertEqual(parsed, header); XCTAssertEqual(used, wire.count)
        }
    }
    func testPacketErrorsRemainDistinct() {
        var corrupt = ZCodec.packet([65, 66], end: .end, format: .binary32); corrupt[0] ^= 1
        let samples: [([UInt8], ZPacketError)] = [
            (corrupt, .crcMismatch), ([24, 1], .invalidEscape),
            ([24, ZEnd.end.rawValue, 24, 1], .invalidChecksumEncoding),
            ([UInt8](repeating: 65, count: TransferLimits.packetBytes + 1), .packetTooLarge),
            ([65] + [UInt8](repeating: 24, count: 5), .cancelled)
        ]
        for (wire, expected) in samples {
            guard case let .invalid(error) = ZCodec.parsePacketDetailed(wire, format: .binary32) else {
                XCTFail("missing error \(expected)"); continue
            }
            XCTAssertEqual(error, expected)
            if case .invalid = ZCodec.parsePacket(wire, format: .binary32) {} else { XCTFail("legacy wrapper") }
        }
    }
    func testCorruptDownloadRequestsLastValidOffsetAndKeepsSSHDataIsolated() throws {
        for format in [ZFormat.binary16, .binary32] {
            let directory = try temp(), prefix = [UInt8](repeating: 65, count: 2048), suffix = [UInt8](repeating: 66, count: 4096)
            let engine = receiver(directory, size: prefix.count + suffix.count, format: format)
            var replies: [[UInt8]] = [], terminal: [UInt8] = [], retries = 0
            engine.onWire = { replies.append($0) }; engine.onTerminal = { terminal += $0 }
            engine.onEvent = { if case .retry = $0 { retries += 1 } }
            feed(engine, ZCodec.packet(prefix, end: .stream, format: format), fragment: 7)
            var corrupt = ZCodec.packet(suffix, end: .end, format: format); corrupt[0] ^= 1
            feed(engine, corrupt + Array("residual *not a command\r".utf8), fragment: 11)
            XCTAssertFalse(engine.hasFailed); XCTAssertTrue(engine.isBusy); XCTAssertEqual(retries, 1)
            guard case let .value(header, _) = ZCodec.parseHeader(try XCTUnwrap(replies.last)) else { return XCTFail("no ZRPOS") }
            XCTAssertEqual(header.type, ZFrame.rpos.rawValue); XCTAssertEqual(header.position, UInt32(prefix.count))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("data.bin").path))
            feed(engine, ZCodec.header(ZHeader(.data, position: UInt32(prefix.count), format: format)) +
                ZCodec.packet(suffix, end: .end, format: format), fragment: 3)
            finish(engine, size: prefix.count + suffix.count)
            XCTAssertFalse(engine.hasFailed); XCTAssertFalse(engine.isBusy); XCTAssertTrue(terminal.isEmpty)
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("data.bin")), Data(prefix + suffix))
            engine.consume(Array("shell prompt$ ".utf8)); XCTAssertEqual(terminal, Array("shell prompt$ ".utf8))
        }
    }
    func testInvalidEscapeAndTruncatedFrameRecoverWithoutPublishingCorruptData() throws {
        for broken in [[UInt8](arrayLiteral: 65, 24, 1), [65, 66, 24, 107, 24, 1]] {
            let directory = try temp(), engine = receiver(directory, size: 2)
            engine.consume(broken)
            XCTAssertFalse(engine.hasFailed)
            engine.consume(ZCodec.header(ZHeader(.data)) + ZCodec.packet([65, 66], end: .end, format: .hex))
            finish(engine, size: 2)
            XCTAssertFalse(engine.hasFailed)
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("data.bin")), Data([65, 66]))
        }
    }
    func testOversizedPacketFailsClosedInsteadOfRetryingForever() throws {
        let directory = try temp(), engine = receiver(directory, size: 100_000)
        var retries = 0, failure = ""
        engine.onEvent = { event in
            if case .retry = event { retries += 1 }
            if case .failed(let text) = event { failure = text }
        }
        engine.consume([UInt8](repeating: 65, count: 65_537))
        XCTAssertTrue(engine.hasFailed); XCTAssertEqual(retries, 0); XCTAssertTrue(failure.contains("64 KiB"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
    func testMaximalEscapedPacketWithNextPacketInSameReadDoesNotOverflow() throws {
        let directory = try temp(), first = [UInt8](repeating: 0, count: 65_536), second: [UInt8] = [1, 2, 3]
        let engine = receiver(directory, size: first.count + second.count)
        engine.consume(ZCodec.packet(first, end: .stream, format: .binary32) + ZCodec.packet(second, end: .end, format: .binary32))
        finish(engine, size: first.count + second.count)
        XCTAssertFalse(engine.hasFailed); XCTAssertFalse(engine.isBusy)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("data.bin")), Data(first + second))
    }
    func testThreeRetriesThenFailureDeletesPartialFile() throws {
        let directory = try temp(), engine = receiver(directory, size: 2)
        var wire = ZCodec.packet([65, 66], end: .end, format: .binary32); wire[0] ^= 1
        for attempt in 1...4 {
            if attempt > 1 { engine.consume(ZCodec.header(ZHeader(.data, format: .binary32))) }
            engine.consume(wire)
            XCTAssertEqual(engine.hasFailed, attempt == 4)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
    func testRecoveryDeadlineCannotBeExtendedWithGarbage() throws {
        let directory = try temp(), engine = receiver(directory, size: 2)
        let now = Date()
        engine.consume([65, 24, 1])
        for seconds in [6, 12, 18] {
            engine.consume(Array("still not a valid protocol frame".utf8))
            engine.tick(now: now.addingTimeInterval(Double(seconds)))
        }
        XCTAssertTrue(engine.hasFailed)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
    func testRecoveryDiscardAndRetainedBufferAreBounded() throws {
        let directory = try temp(), engine = receiver(directory, size: 2)
        var diagnostics: [ZTransferDiagnostic] = []
        engine.onDiagnostic = { diagnostics.append($0) }
        engine.consume([65, 24, 1]); engine.consume([UInt8](repeating: 65, count: ZModemTransfer.recoveryByteLimit + 1))
        XCTAssertTrue(engine.hasFailed)
        XCTAssertEqual(diagnostics.last?.firstErrorCode, "invalidEscape")
        XCTAssertEqual(diagnostics.last?.failureCode, "recovery-byte-limit")
        XCTAssertGreaterThan(diagnostics.last?.discardedBytes ?? 0, Int64(ZModemTransfer.recoveryByteLimit))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let other = receiver(try temp(), size: 2)
        other.consume([UInt8](repeating: 17, count: 140_000))
        XCTAssertTrue(other.hasFailed)
    }
    func testRecoveryDrainsMoreThanOneMiBAndPreservesOriginalCauseAfterSuccess() throws {
        let directory = try temp(), engine = receiver(directory, size: 4)
        var diagnostics: [ZTransferDiagnostic] = [], terminal: [UInt8] = []
        engine.onDiagnostic = { diagnostics.append($0) }; engine.onTerminal = { terminal += $0 }
        engine.consume(ZCodec.packet([65, 66], end: .stream, format: .binary32))
        var corrupt = ZCodec.packet([67, 68], end: .end, format: .binary32); corrupt[0] ^= 1
        engine.consume(corrupt)
        engine.consume([UInt8](repeating: 65, count: 2 * 1024 * 1024))
        XCTAssertFalse(engine.hasFailed)
        engine.consume(ZCodec.header(ZHeader(.data, position: 2, format: .binary32)) +
            ZCodec.packet([67, 68], end: .end, format: .binary32))
        finish(engine, size: 4)
        XCTAssertFalse(engine.isBusy); XCTAssertTrue(terminal.isEmpty)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("data.bin")), Data([65, 66, 67, 68]))
        XCTAssertEqual(diagnostics.last?.firstErrorCode, "crcMismatch")
        XCTAssertNil(diagnostics.last?.failureCode)
        XCTAssertGreaterThan(diagnostics.last?.discardedBytes ?? 0, 2 * 1024 * 1024)
    }
    func testRecoveryRequestDoesNotResetDiscardBudget() throws {
        let engine = receiver(try temp(), size: 2), now = Date()
        var final: ZTransferDiagnostic?
        engine.onDiagnostic = { final = $0 }
        engine.consume([65, 24, 1])
        engine.consume([UInt8](repeating: 65, count: 8 * 1024 * 1024))
        engine.tick(now: now.addingTimeInterval(6))
        engine.consume([UInt8](repeating: 65, count: 8 * 1024 * 1024))
        XCTAssertTrue(engine.hasFailed)
        XCTAssertEqual(final?.retry, 2); XCTAssertEqual(final?.failureCode, "recovery-byte-limit")
    }
    func testReceiverAdvertisesSegmentedStreamingWithCRC32AndControlEscaping() throws {
        let engine = ZModemTransfer(); var wire: [UInt8] = []
        engine.onWire = { wire = $0 }; engine.consume(ZCodec.header(ZHeader(.rqinit)))
        guard case let .value(header, _) = ZCodec.parseHeader(wire) else { return XCTFail("missing invitation") }
        XCTAssertEqual(header.type, ZFrame.rinit.rawValue)
        XCTAssertEqual(Int(header.bytes[0]) | Int(header.bytes[1]) << 8, 32 * 1024)
        XCTAssertEqual(header.bytes[3], 0x63)
    }
    func testSynchronizationPacketRequiresAckBeforeEOFIncludingEmptyFile() throws {
        for size in [0, 1, 1024] {
            let file = try temp().appendingPathComponent("small.bin")
            try Data(repeating: 65, count: size).write(to: file)
            let engine = ZModemTransfer(); var writes: [[UInt8]] = []
            engine.onWire = { writes.append($0) }
            try engine.prepareUpload([UploadFile(url: file)])
            engine.consume(ZCodec.header(ZHeader(.rinit, position: 0x23000000)))
            writes = []; engine.consume(ZCodec.header(ZHeader(.rpos)))
            XCTAssertEqual(writes.count, 1)
            guard case let .value(header, used) = ZCodec.parseHeader(writes[0]),
                  case let .value(bytes, end, packetUsed) = ZCodec.parsePacketDetailed(Array(writes[0].dropFirst(used)), format: header.format)
            else { return XCTFail("invalid synchronization segment") }
            XCTAssertEqual(header.type, ZFrame.data.rawValue); XCTAssertEqual(bytes.count, size)
            XCTAssertEqual(end, .ackEnd); XCTAssertEqual(used + packetUsed, writes[0].count)
            engine.consume(ZCodec.header(ZHeader(.ack, position: UInt32(size))))
            guard case let .value(eof, _) = ZCodec.parseHeader(try XCTUnwrap(writes.last)) else { return XCTFail("missing EOF") }
            XCTAssertEqual(eof.type, ZFrame.eof.rawValue); XCTAssertEqual(eof.position, UInt32(size))
            XCTAssertFalse(engine.hasFailed)
        }
    }
    func testDuplicateRewindsAreCoalescedWithoutExtendingSynchronizationDeadline() throws {
        let file = try temp().appendingPathComponent("rewind.bin")
        try Data(repeating: 65, count: 200_000).write(to: file)
        let engine = ZModemTransfer(); var writes: [[UInt8]] = [], retries = 0
        var final: ZTransferDiagnostic?
        engine.onWire = { writes.append($0) }; engine.onDiagnostic = { final = $0 }
        engine.onEvent = { if case .retry = $0 { retries += 1 } }
        try engine.prepareUpload([UploadFile(url: file)])
        engine.consume(ZCodec.header(ZHeader(.rinit)))
        engine.consume(ZCodec.header(ZHeader(.rpos)))
        engine.consume(ZCodec.header(ZHeader(.ack, position: 1024)))
        writes = []; engine.consume(ZCodec.header(ZHeader(.rpos, position: 4096)))
        let now = Date()
        for _ in 0..<20 { engine.consume(ZCodec.header(ZHeader(.rpos, position: 4096))) }
        XCTAssertEqual(writes.count, 1); XCTAssertEqual(retries, 1)
        for seconds in [6, 12, 18] {
            engine.consume(ZCodec.header(ZHeader(.rpos, position: 4096)))
            engine.tick(now: now.addingTimeInterval(Double(seconds)))
        }
        XCTAssertTrue(engine.hasFailed)
        XCTAssertEqual(retries, 3); XCTAssertEqual(final?.firstErrorCode, "peer-rpos")
        XCTAssertEqual(final?.failureCode, "retry-limit")
    }
    func testRewindInFinalSegmentWaitsForAckBeforeResendingEOF() throws {
        let file = try temp().appendingPathComponent("last.bin")
        try Data(repeating: 65, count: 2500).write(to: file)
        let engine = ZModemTransfer(); var writes: [[UInt8]] = []
        engine.onWire = { writes.append($0) }
        try engine.prepareUpload([UploadFile(url: file)])
        engine.consume(ZCodec.header(ZHeader(.rinit)))
        engine.consume(ZCodec.header(ZHeader(.rpos)))
        engine.consume(ZCodec.header(ZHeader(.ack, position: 1024)))
        writes = []; engine.consume(ZCodec.header(ZHeader(.rpos, position: 2400)))
        guard case let .value(header, used) = ZCodec.parseHeader(writes[0]),
              case let .value(bytes, end, packetUsed) = ZCodec.parsePacketDetailed(Array(writes[0].dropFirst(used)), format: header.format)
        else { return XCTFail("invalid final synchronization segment") }
        XCTAssertEqual(header.position, 2400); XCTAssertEqual(bytes.count, 100)
        XCTAssertEqual(end, .ackEnd); XCTAssertEqual(used + packetUsed, writes[0].count)
        engine.consume(ZCodec.header(ZHeader(.rpos, position: 2400))); XCTAssertEqual(writes.count, 1)
        engine.consume(ZCodec.header(ZHeader(.ack, position: 2500)))
        guard case let .value(eof, _) = ZCodec.parseHeader(try XCTUnwrap(writes.last)) else { return XCTFail("missing EOF") }
        XCTAssertEqual(eof.type, ZFrame.eof.rawValue); XCTAssertEqual(eof.position, 2500)
    }
    func testCancelDuringRecoveryAndZCommandAreStillRejected() throws {
        for terminalBytes in [[UInt8](repeating: 24, count: 5), ZCodec.header(ZHeader(.command))] {
            let engine = receiver(try temp(), size: 2)
            engine.consume([65, 24, 1])
            feed(engine, terminalBytes, fragment: 1)
            XCTAssertTrue(engine.hasFailed)
            var output: [UInt8] = []; engine.onTerminal = { output += $0 }
            engine.consume(Array("must never leak\r".utf8)); XCTAssertTrue(output.isEmpty)
        }
    }
    func testPeerConfirmedUploadProgressAndNonzeroRewind() throws {
        let file = try temp().appendingPathComponent("data.bin")
        try Data(repeating: 65, count: 200_000).write(to: file)
        let engine = ZModemTransfer()
        var confirmed: Int64 = -1, queued: Int64 = -1
        engine.onEvent = { event in
            if case let .progress(_, bytes, _) = event { confirmed = bytes }
            if case let .sending(_, bytes, _) = event { queued = bytes }
        }
        try engine.prepareUpload([UploadFile(url: file)])
        engine.consume(ZCodec.header(ZHeader(.rinit, position: 0x23000000)))
        engine.consume(ZCodec.header(ZHeader(.rpos)))
        XCTAssertEqual(confirmed, 0); XCTAssertEqual(queued, 1024)
        engine.consume(ZCodec.header(ZHeader(.ack, position: 1024)))
        XCTAssertEqual(confirmed, 1024); XCTAssertEqual(queued, 66_560)
        engine.consume(ZCodec.header(ZHeader(.ack, position: 66_560)))
        XCTAssertEqual(confirmed, 66_560); XCTAssertEqual(queued, 132_096)
        engine.consume(ZCodec.header(ZHeader(.rpos, position: 70_000)))
        XCTAssertFalse(engine.hasFailed); XCTAssertEqual(confirmed, 70_000); XCTAssertEqual(queued, 71_024)
        engine.consume(ZCodec.header(ZHeader(.ack, position: 65_536))) // delayed duplicate
        XCTAssertFalse(engine.hasFailed)
        engine.consume(ZCodec.header(ZHeader(.ack, position: 71_024)))
        XCTAssertEqual(confirmed, 71_024); XCTAssertEqual(queued, 136_560)
    }
    func testInitialResumeAndFutureOffsetsAreRejected() throws {
        let file = try temp().appendingPathComponent("data.bin")
        try Data(repeating: 65, count: 200_000).write(to: file)
        for initial in [true, false] {
            let engine = ZModemTransfer(); try engine.prepareUpload([UploadFile(url: file)])
            engine.consume(ZCodec.header(ZHeader(.rinit)))
            if !initial { engine.consume(ZCodec.header(ZHeader(.rpos))) }
            engine.consume(ZCodec.header(ZHeader(.rpos, position: initial ? 1 : 65_537)))
            XCTAssertTrue(engine.hasFailed)
        }
    }
    func testPeerReceiveWindowIsRespectedAndWritesAreBatched() throws {
        let file = try temp().appendingPathComponent("data.bin")
        try Data(repeating: 65, count: 5000).write(to: file)
        let engine = ZModemTransfer(); var writes: [[UInt8]] = [], queued: Int64 = 0
        engine.onWire = { writes.append($0) }
        engine.onEvent = { if case let .sending(_, bytes, _) = $0 { queued = bytes } }
        try engine.prepareUpload([UploadFile(url: file)])
        engine.consume(ZCodec.header(ZHeader(.rinit, position: 0x23000800)))
        writes = []; engine.consume(ZCodec.header(ZHeader(.rpos)))
        XCTAssertEqual(writes.count, 1); XCTAssertEqual(queued, 1024)
        writes = []; engine.consume(ZCodec.header(ZHeader(.ack, position: 1024)))
        XCTAssertEqual(writes.count, 1); XCTAssertEqual(queued, 3072)
        XCTAssertLessThan(writes[0].count, 2 * 2048 + 100)
    }
    func testPairRecoversCorruptionAtNonzeroOffsetAndContinuesNextBatch() throws {
        for fragment in [1, 37, 8192] {
            try runPair(fragment: fragment, corrupt: true)
        }
    }
    func testNormalBatchFullByteRangeAndEmptyFile() throws { try runPair(fragment: 7, corrupt: false) }
    private func runPair(fragment: Int, corrupt: Bool) throws {
        let source = try temp(), destination = try temp()
        let files = [0, 257, fragment == 1 ? 8193 : 160_000].enumerated().map { i, size in (source.appendingPathComponent("file\(i).bin"), size) }
        for (url, size) in files { try Data((0..<size).map { UInt8(truncatingIfNeeded: $0) }).write(to: url) }
        let sender = ZModemTransfer(), receiver = ZModemTransfer()
        var queue: [(Bool, [UInt8])] = [], flipped = false, sends = 0, receives = 0, retries = 0
        sender.onWire = { wire in
            var wire = wire
            if corrupt, !flipped,
               case let .value(header, used) = ZCodec.parseHeader(wire), header.type == ZFrame.data.rawValue {
                var index = used, verifiedPackets = 0
                for _ in 0..<2 {
                    guard case let .value(_, _, size) = ZCodec.parsePacketDetailed(Array(wire[index...]), format: header.format) else { break }
                    index += size; verifiedPackets += 1
                }
                // Pick a known unescaped printable payload byte after a verified prefix.
                if verifiedPackets == 2, let change = (index..<min(index + 500, wire.count)).first(where: { wire[$0] == 65 }) {
                    wire[change] = 66; flipped = true
                }
            }
            queue.append((true, wire))
        }
        receiver.onWire = { queue.append((false, $0)) }
        sender.onEvent = { event in
            if case .completed = event { sends += 1 }
            if case let .failed(text) = event { XCTFail("sender: \(text)") }
        }
        receiver.onEvent = { event in
            if case .offer = event { do { try receiver.acceptDownload(in: destination) } catch { XCTFail("\(error)") } }
            if case .completed = event { receives += 1 }
            if case .retry = event { retries += 1 }
            if case let .failed(text) = event { XCTFail("receiver: \(text)") }
        }
        for batch in 1...2 {
            try sender.prepareUpload(try files.map { try UploadFile(url: $0.0) })
            receiver.consume(ZCodec.header(ZHeader(.rqinit)))
            var steps = 0
            while !queue.isEmpty && steps < 10_000 {
                let (toReceiver, bytes) = queue.removeFirst(); steps += 1
                feed(toReceiver ? receiver : sender, bytes, fragment: fragment)
            }
            XCTAssertLessThan(steps, 10_000); XCTAssertEqual(sends, batch); XCTAssertEqual(receives, batch)
        }
        XCTAssertEqual(flipped, corrupt); XCTAssertEqual(retries, corrupt ? 1 : 0)
        for (url, _) in files {
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: destination.appendingPathComponent(url.lastPathComponent)))
            let secondName = SafeTransferName.renamed(url.lastPathComponent, index: 1)
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: destination.appendingPathComponent(secondName)))
        }
    }
    func testProgressWaitsForPeerAndConfirmationNeverAutoCloses() {
        var state = TransferPresentation(); state.consume(.started(upload: true), at: 0)
        state.consume(.fileStarted(name: "data", size: 100), at: 0)
        XCTAssertEqual(state.fraction, 0)
        state.consume(.sending(name: "data", bytes: 100, total: 100), at: 1)
        state.consume(.stage(.confirmingFile), at: 1)
        XCTAssertEqual(state.bytes, 0); XCTAssertEqual(state.sentBytes, 100); XCTAssertEqual(state.fraction, 0)
        XCTAssertTrue(state.isActive); XCTAssertFalse(state.mayAutoClose)
        state.tick(at: 7); XCTAssertEqual(state.stageElapsed, 6); XCTAssertTrue(state.statusText.contains(L10n.text("transfer_presentation.waiting_s", "6")))
        state.consume(.progress(name: "data", bytes: 100, total: 100), at: 8)
        state.consume(.stage(.finishing), at: 8)
        XCTAssertEqual(state.fraction, 1); XCTAssertFalse(state.mayAutoClose)
        state.consume(.completed(files: 1, skipped: 0), at: 9); XCTAssertTrue(state.mayAutoClose)
    }
    func testProgressRecoveryRateAndSameNameNextFile() {
        var state = TransferPresentation(); state.consume(.started(upload: true), at: 0)
        state.consume(.fileStarted(name: "same", size: 100), at: 0)
        state.consume(.progress(name: "same", bytes: 50, total: 100), at: 1)
        XCTAssertEqual(state.bytesPerSecond, 50)
        state.consume(.retry(reason: "CRC", offset: 50, attempt: 1), at: 2)
        XCTAssertEqual(state.phase, .recovering); XCTAssertEqual(state.retryCount, 1); XCTAssertEqual(state.bytesPerSecond, 0)
        state.tick(at: 5); XCTAssertTrue(state.isActive)
        state.consume(.progress(name: "same", bytes: 100, total: 100), at: 6)
        state.consume(.fileStarted(name: "same", size: 100), at: 7)
        XCTAssertEqual(state.bytes, 0); XCTAssertEqual(state.sentBytes, 0); XCTAssertEqual(state.fraction, 0)
        state.consume(.progress(name: "same", bytes: 50, total: 100), at: 8)
        state.tick(at: 11); XCTAssertEqual(state.bytesPerSecond, 0)
        state.interrupt("transport closed"); XCTAssertFalse(state.isActive)
    }
}
