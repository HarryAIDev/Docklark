import Foundation
import XCTest
@testable import SessionCore

final class DownloadTailRecoveryTests: XCTestCase {
    private final class Receiver {
        let engine = ZModemTransfer()
        let directory: URL
        var wire: [[UInt8]] = []
        var diagnostics: [ZTransferDiagnostic] = []
        var saved = 0
        var completed: [Int] = []
        var screen: [UInt8] = []
        init(directory: URL) {
            self.directory = directory
            engine.onWire = { [weak self] in self?.wire.append($0) }
            engine.onDiagnostic = { [weak self] in self?.diagnostics.append($0) }
            engine.onTerminal = { [weak self] in self?.screen += $0 }
            engine.onEvent = { [weak self] event in
                guard let self else { return }
                switch event {
                case .offer: try! self.engine.acceptDownload(in: self.directory)
                case .saved: self.saved += 1
                case let .completed(files, _): self.completed.append(files)
                default: break
                }
            }
            engine.consume(ZCodec.header(ZHeader(.rqinit)))
        }
        func file(_ bytes: [UInt8], name: String = "file.bin", declaredSize: Int? = nil,
                  format: ZFormat = .binary32, lastEnd: ZEnd = .end) {
            engine.consume(ZCodec.header(ZHeader(.file, format: format)) +
                ZCodec.packet(Array("\(name)\0\(declaredSize ?? bytes.count) 0\0".utf8), end: .ackEnd, format: format))
            engine.consume(ZCodec.header(ZHeader(.data, format: format)))
            for start in stride(from: 0, to: max(1, bytes.count), by: 1024) {
                let end = min(start + 1024, bytes.count)
                engine.consume(ZCodec.packet(Array(bytes[start..<end]),
                    end: end == bytes.count ? lastEnd : .stream, format: format))
            }
        }
        var probes: [ZTransferDiagnostic] { diagnostics.filter { $0.code == "receive-tail-probe" } }
        func finish() { engine.consume(ZCodec.header(ZHeader(.fin)) + [79, 79]) }
    }
    private func receiver() throws -> Receiver {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return Receiver(directory: directory)
    }
    private func contents(_ receiver: Receiver, _ name: String = "file.bin") throws -> [UInt8] {
        Array(try Data(contentsOf: receiver.directory.appendingPathComponent(name)))
    }
    private func partialEOF(_ receiver: Receiver, size: Int, held: Int = 1, format: ZFormat = .binary32) -> [UInt8] {
        let eof = ZCodec.header(ZHeader(.eof, position: UInt32(size), format: format))
        receiver.engine.consume(Array(eof.dropLast(held)))
        return eof
    }

    func testReportedOffsetsRecoverRetainedSuffixAndRepeatedEOFWithoutDuplicateSave() throws {
        for (size, held, buffered) in [(1_133_600, 2, 15), (6274, 2, 16), (1719, 3, 14)] {
            let receiver = try receiver(), bytes = (0..<size).map { UInt8(truncatingIfNeeded: $0) }
            receiver.file(bytes)
            let eof = partialEOF(receiver, size: size, held: held)
            XCTAssertEqual(eof.count - held, buffered)
            receiver.engine.tick(now: Date().addingTimeInterval(6))
            XCTAssertEqual(receiver.probes.count, 1)
            XCTAssertEqual(receiver.probes.last?.bufferedBytes, buffered)
            XCTAssertEqual(receiver.probes.last?.expectedSize, Int64(size))
            XCTAssertEqual(receiver.probes.last?.waitingFor, "header")
            XCTAssertEqual(receiver.wire.last, ZCodec.header(ZHeader(.ack, position: UInt32(size))))
            XCTAssertEqual(receiver.saved, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: receiver.directory.appendingPathComponent("file.bin").path))
            // The repeated EOF flushes the OLD suffix but has its own suffix held.
            receiver.engine.consume(Array(eof.suffix(held)) + Array(eof.dropLast(held)))
            XCTAssertEqual(receiver.saved, 1)
            receiver.engine.consume(Array(eof.suffix(held)))
            receiver.finish()
            receiver.engine.consume(Array("prompt> ".utf8))
            XCTAssertFalse(receiver.engine.hasFailed); XCTAssertFalse(receiver.engine.isBusy)
            XCTAssertEqual(receiver.completed, [1]); XCTAssertEqual(receiver.saved, 1)
            XCTAssertEqual(try contents(receiver), bytes)
            XCTAssertEqual(receiver.screen, Array("prompt> ".utf8))
        }
    }
    func testEveryHeaderSplitAcrossFormatsAndEmptyFilePreservesCRCValidation() throws {
        for format in [ZFormat.hex, .binary16, .binary32] {
            for size in [0, 3] {
                let bytes = [UInt8](repeating: 42, count: size)
                let eof = ZCodec.header(ZHeader(.eof, position: UInt32(size), format: format))
                for split in 1..<eof.count {
                    // A HEX header may already be complete before its optional XON.
                    guard case .incomplete = ZCodec.parseHeader(Array(eof.prefix(split))) else { continue }
                    let receiver = try receiver(); receiver.file(bytes, format: format)
                    receiver.engine.consume(Array(eof.prefix(split)))
                    receiver.engine.tick(now: Date().addingTimeInterval(6))
                    XCTAssertEqual(receiver.probes.count, 1)
                    XCTAssertEqual(receiver.saved, 0)
                    for byte in eof.dropFirst(split) { receiver.engine.consume([byte]) }
                    receiver.finish()
                    XCTAssertEqual(receiver.completed, [1]); XCTAssertFalse(receiver.engine.hasFailed)
                    XCTAssertEqual(try contents(receiver), bytes)
                }
            }
        }
    }
    func testNormalBoundaryDownloadsDoNotEmitProbes() throws {
        for size in [0, 32767, 32768, 32769] {
            let receiver = try receiver(), bytes = [UInt8](repeating: 65, count: size)
            receiver.file(bytes)
            receiver.engine.consume(ZCodec.header(ZHeader(.eof, position: UInt32(size), format: .binary32)))
            receiver.finish()
            XCTAssertTrue(receiver.probes.isEmpty); XCTAssertFalse(receiver.engine.hasFailed)
            XCTAssertEqual(try contents(receiver), bytes)
        }
    }
    func testPartialPayloadOrIncompleteFileNeverReceivesEndOffsetProbe() throws {
        for streamOpen in [false, true] {
            let receiver = try receiver()
            receiver.file([1, 2], declaredSize: streamOpen ? 2 : 3, lastEnd: streamOpen ? .stream : .end)
            _ = partialEOF(receiver, size: 3)
            receiver.engine.tick(now: Date().addingTimeInterval(6))
            XCTAssertTrue(receiver.probes.isEmpty); XCTAssertEqual(receiver.saved, 0)
            receiver.engine.tick(now: Date().addingTimeInterval(46))
            XCTAssertTrue(receiver.engine.hasFailed)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: receiver.directory.path).isEmpty)
        }
    }
    func testProbeBudgetAndOriginalDeadlineRemainBounded() throws {
        let receiver = try receiver(); receiver.file([1, 2, 3]); _ = partialEOF(receiver, size: 3)
        let start = Date()
        for seconds in [6.0, 12, 18] { receiver.engine.tick(now: start.addingTimeInterval(seconds)) }
        XCTAssertEqual(receiver.probes.count, 3); XCTAssertFalse(receiver.engine.hasFailed)
        receiver.engine.tick(now: start.addingTimeInterval(24))
        XCTAssertTrue(receiver.engine.hasFailed); XCTAssertEqual(receiver.probes.count, 3)
        XCTAssertEqual(receiver.diagnostics.last?.failureCode, "retry-limit")
        XCTAssertEqual(receiver.diagnostics.last?.firstErrorCode, "receive-tail-stalled")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: receiver.directory.path).isEmpty)

        let late = try self.receiver(); late.file([1]); _ = partialEOF(late, size: 1)
        late.engine.tick(now: Date().addingTimeInterval(6))
        late.engine.tick(now: Date().addingTimeInterval(46))
        XCTAssertEqual(late.diagnostics.last?.failureCode, "protocol-timeout")
        XCTAssertEqual(late.probes.count, 1)
    }
    func testRetainedPacketChecksumRetriesFromLastValidatedWrite() throws {
        for format in [ZFormat.binary16, .binary32] {
            let receiver = try receiver()
            receiver.engine.consume(ZCodec.header(ZHeader(.file, format: format)) +
                ZCodec.packet(Array("file.bin\04 0\0".utf8), end: .ackEnd, format: format))
            receiver.engine.consume(ZCodec.header(ZHeader(.data, format: format)))
            receiver.engine.consume(ZCodec.packet([65, 66], end: .stream, format: format))
            let packet = ZCodec.packet([67, 68], end: .ackEnd, format: format)
            receiver.engine.consume(Array(packet.dropLast(1)))
            receiver.engine.tick(now: Date().addingTimeInterval(6))
            XCTAssertTrue(receiver.probes.isEmpty)
            XCTAssertEqual(receiver.wire.last, ZCodec.header(ZHeader(.rpos, position: 2)))
            XCTAssertEqual(receiver.saved, 0)
            receiver.engine.consume(Array(packet.suffix(1)) + ZCodec.header(ZHeader(.data, position: 2, format: format)) +
                ZCodec.packet([67, 68], end: .end, format: format))
            receiver.engine.consume(ZCodec.header(ZHeader(.eof, position: 4, format: format)))
            receiver.finish()
            XCTAssertFalse(receiver.engine.hasFailed); XCTAssertEqual(receiver.completed, [1])
            XCTAssertEqual(try contents(receiver), [65, 66, 67, 68]); XCTAssertTrue(receiver.screen.isEmpty)
        }
    }
    func testSmallerRetransmissionPacketsDoNotDuplicateValidatedBytes() throws {
        let receiver = try receiver()
        receiver.engine.consume(ZCodec.header(ZHeader(.file, format: .binary32)) +
            ZCodec.packet(Array("file.bin\04 0\0".utf8), end: .ackEnd, format: .binary32))
        receiver.engine.consume(ZCodec.header(ZHeader(.data, format: .binary32)))
        let packet = ZCodec.packet([1, 2, 3, 4], end: .ackEnd, format: .binary32)
        receiver.engine.consume(Array(packet.dropLast(1)))
        receiver.engine.tick(now: Date().addingTimeInterval(6))
        receiver.engine.consume(Array(packet.suffix(1)))
        // sz may reduce its block size after a retransmission request.
        for position in 0..<4 {
            receiver.engine.consume(ZCodec.header(ZHeader(.data, position: UInt32(position), format: .binary32)) +
                ZCodec.packet([UInt8(position + 1)], end: .ackEnd, format: .binary32))
            XCTAssertEqual(receiver.wire.last, ZCodec.header(ZHeader(.ack, position: UInt32(position + 1))))
        }
        receiver.engine.consume(ZCodec.header(ZHeader(.eof, position: 4)))
        receiver.finish()
        XCTAssertEqual(receiver.completed, [1]); XCTAssertFalse(receiver.engine.hasFailed)
        XCTAssertEqual(try contents(receiver), [1, 2, 3, 4])
    }
    func testPartialPacketProbeCannotRepeatBeforeRetryDeadline() throws {
        let receiver = try receiver()
        receiver.engine.consume(ZCodec.header(ZHeader(.file, format: .binary32)) +
            ZCodec.packet(Array("file.bin\03 0\0".utf8), end: .ackEnd, format: .binary32))
        receiver.engine.consume(ZCodec.header(ZHeader(.data, format: .binary32)))
        receiver.engine.consume(Array(ZCodec.packet([1, 2, 3], end: .ackEnd, format: .binary32).dropLast(1)))
        let start = Date()
        receiver.engine.tick(now: start.addingTimeInterval(6))
        let count = receiver.wire.count
        for seconds in [6.001, 6.1, 7, 9, 10.9] { receiver.engine.tick(now: start.addingTimeInterval(seconds)) }
        XCTAssertEqual(receiver.wire.count, count)
        receiver.engine.tick(now: start.addingTimeInterval(11.1))
        XCTAssertEqual(receiver.wire.count, count + 1)
        XCTAssertFalse(receiver.engine.hasFailed)
        receiver.engine.cancel()
    }
    func testRepeatedIdenticalOfferBeforeDataDoesNotChangeDestinationOrRestartFile() throws {
        let receiver = try receiver()
        let header = ZCodec.header(ZHeader(.file, format: .binary32))
        let info = ZCodec.packet(Array("file.bin\03 0\0".utf8), end: .ackEnd, format: .binary32)
        receiver.engine.consume(header + info)
        let replies = receiver.wire.count
        receiver.engine.consume(header + info)
        XCTAssertEqual(receiver.wire.count, replies)
        receiver.engine.consume(ZCodec.header(ZHeader(.data, format: .binary32)) +
            ZCodec.packet([1, 2, 3], end: .end, format: .binary32))
        receiver.engine.consume(ZCodec.header(ZHeader(.eof, position: 3))); receiver.finish()
        XCTAssertFalse(receiver.engine.hasFailed); XCTAssertEqual(receiver.saved, 1)
        XCTAssertEqual(try contents(receiver), [1, 2, 3])

        let changed = try self.receiver(); changed.engine.consume(header + info)
        changed.engine.consume(header + ZCodec.packet(Array("changed.bin\03 0\0".utf8), end: .ackEnd, format: .binary32))
        XCTAssertTrue(changed.engine.hasFailed); XCTAssertEqual(changed.saved, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: changed.directory.path).isEmpty)
    }
    func testBatchBudgetDoesNotResetWhenNextFileStarts() throws {
        let receiver = try receiver()
        for index in 0..<5 {
            receiver.file([1, 2, 3], name: "file-\(index).bin")
            let eof = partialEOF(receiver, size: 3), start = Date()
            for seconds in [6.0, 12, 18] { receiver.engine.tick(now: start.addingTimeInterval(seconds)) }
            if index < 4 { receiver.engine.consume(Array(eof.suffix(1))) }
        }
        XCTAssertEqual(receiver.probes.count, 12); XCTAssertEqual(receiver.saved, 4)
        XCTAssertTrue(receiver.engine.hasFailed)
        XCTAssertEqual(receiver.diagnostics.last?.failureCode, "retry-limit")
    }
    func testBadCRCWrongOffsetAndEarlyFINCannotPublishFile() throws {
        for fault in 0..<3 {
            let receiver = try receiver(); receiver.file([1, 2, 3])
            var eof = ZCodec.header(ZHeader(.eof, position: fault == 1 ? 4 : 3, format: .hex))
            if fault == 0 { eof[4] ^= 1 }
            if fault == 2 { eof = ZCodec.header(ZHeader(.fin)) }
            receiver.engine.consume(eof)
            XCTAssertEqual(receiver.saved, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: receiver.directory.appendingPathComponent("file.bin").path))
            receiver.engine.cancel()
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: receiver.directory.path).isEmpty)
        }
    }
    func testNewSameSizeFileClearsOldEOFAllowance() throws {
        let receiver = try receiver(); receiver.file([1, 2, 3])
        let eof = partialEOF(receiver, size: 3)
        receiver.engine.tick(now: Date().addingTimeInterval(6))
        receiver.engine.consume(Array(eof.suffix(1)))
        receiver.file([4, 5], name: "second.bin", declaredSize: 3)
        receiver.engine.consume(eof)
        XCTAssertEqual(receiver.saved, 1)
        XCTAssertFalse(receiver.diagnostics.contains { $0.code == "duplicate-eof" })
        XCTAssertEqual(receiver.diagnostics.last?.receiveTailProbes, 0)
        receiver.engine.cancel()
        XCTAssertEqual(try contents(receiver), [1, 2, 3])
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiver.directory.appendingPathComponent("second.bin").path))
    }
    func testDuplicateEOFLimitAndCancelledTransferDoNotLeakProtocolBytes() throws {
        let receiver = try receiver(); receiver.file([1])
        let eof = partialEOF(receiver, size: 1)
        receiver.engine.tick(now: Date().addingTimeInterval(6))
        receiver.engine.consume(Array(eof.suffix(1)))
        for _ in 0..<4 { receiver.engine.consume(eof) }
        XCTAssertEqual(receiver.saved, 1); XCTAssertTrue(receiver.engine.hasFailed)
        XCTAssertEqual(receiver.diagnostics.last?.failureCode, "duplicate-eof-limit")
        XCTAssertTrue(receiver.screen.isEmpty)

        let cancelled = try self.receiver(); cancelled.file([1]); _ = partialEOF(cancelled, size: 1)
        cancelled.engine.cancel(); let writes = cancelled.wire.count
        cancelled.engine.tick(now: Date().addingTimeInterval(6)); cancelled.engine.consume(eof)
        XCTAssertEqual(cancelled.wire.count, writes); XCTAssertTrue(cancelled.screen.isEmpty)
    }
    func testFullProgressWaitsForFileEndAndNeverAutoCloses() {
        var state = TransferPresentation()
        state.consume(.started(upload: false), at: 0)
        state.consume(.offer(ZOffer(name: "file.bin", size: 3)), at: 0)
        state.consume(.progress(name: "file.bin", bytes: 3, total: 3), at: 1)
        state.consume(.stage(.waitingForFileEnd), at: 1)
        state.tick(at: 7)
        XCTAssertEqual(state.fraction, 1); XCTAssertEqual(state.phase, .confirming)
        XCTAssertEqual(state.message, L10n.text("transfer_presentation.waiting_for_file_end"))
        XCTAssertFalse(state.mayAutoClose); XCTAssertEqual(state.stageElapsed, 6)
    }
}
