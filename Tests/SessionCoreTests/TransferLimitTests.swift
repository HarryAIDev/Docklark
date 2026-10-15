import Foundation
import XCTest
@testable import SessionCore

final class TransferLimitTests: XCTestCase {
    private func temp() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
    private func sparse(_ size: Int64, in directory: URL, name: String = UUID().uuidString) throws -> URL {
        let url = directory.appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(size))
        if size > 0 { try handle.seek(toOffset: UInt64(size - 1)); try handle.write(contentsOf: Data([0xab])) }
        return url
    }
    private func offer(_ engine: ZModemTransfer, name: String = "large.bin", size: String) {
        engine.consume(ZCodec.header(ZHeader(.file, format: .binary32)) +
            ZCodec.packet(Array("\(name)\0\(size) 0\0".utf8), end: .ackEnd, format: .binary32))
    }
    func testSparseUploadsBeyondOldLimitsReadTheLastByteWithoutTruncatingOffsets() throws {
        let directory = try temp()
        let sizes: [Int64] = [512 * 1024 * 1024 + 1, 2 * 1024 * 1024 * 1024 + 1, 4_294_967_295]
        for size in sizes {
            let file = try UploadFile(url: sparse(size, in: directory))
            XCTAssertEqual(file.size, size)
            XCTAssertEqual(try file.read(at: size - 1, count: 2), [0xab])
            XCTAssertEqual(try file.read(at: size, count: 1), [])
            XCTAssertNoThrow(try ZModemTransfer().prepareUpload([file]))
        }
    }
    func testFourGiBIsRejectedBeforeDownloadCreationAndUploadPreparation() throws {
        let directory = try temp(), source = try sparse(4_294_967_296, in: directory)
        XCTAssertThrowsError(try UploadFile(url: source)) { XCTAssertTrue($0.localizedDescription.contains("SFTP")) }
        let destination = try temp()
        XCTAssertThrowsError(try DownloadFile(directory: destination, name: "too-large.bin", size: 4_294_967_296))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }
    func testDownloadOffersAcceptMaximumAndDistinguishMalformedSizesFromOversize() throws {
        for size in ["536870913", "2147483649", "4294967295", "4294967296", "-1", "bad", "9223372036854775808"] {
            let engine = ZModemTransfer(), directory = try temp()
            var accepted = false, final: ZTransferDiagnostic?
            engine.onDiagnostic = { final = $0 }
            engine.onEvent = { event in
                if case .offer = event {
                    accepted = true
                    do { try engine.acceptDownload(in: directory) }
                    catch { XCTFail("\(error)") }
                }
            }
            engine.consume(ZCodec.header(ZHeader(.rqinit))); offer(engine, size: size)
            let valid = ["536870913", "2147483649", "4294967295"].contains(size)
            XCTAssertEqual(accepted, valid); XCTAssertEqual(engine.hasFailed, !valid)
            if !valid { XCTAssertEqual(final?.failureCode, size == "4294967296" ? "file-size-limit" : "invalid-file-size") }
            engine.connectionClosed()
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }
    func testTenGiBBatchBoundaryForUploadsAndDownloadOffers() throws {
        let directory = try temp()
        let sizes: [Int64] = [4_294_967_295, 4_294_967_295, 2_147_483_650]
        let files = try sizes.map { try UploadFile(url: sparse($0, in: directory)) }
        XCTAssertNoThrow(try ZModemTransfer().prepareUpload(files))
        let extra = try UploadFile(url: sparse(1, in: directory))
        XCTAssertThrowsError(try ZModemTransfer().prepareUpload(files + [extra]))
        let engine = ZModemTransfer(); var count = 0, final: ZTransferDiagnostic?
        engine.onDiagnostic = { final = $0 }
        engine.onEvent = { if case .offer = $0 { count += 1; engine.skipDownload() } }
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        for (index, size) in sizes.enumerated() { offer(engine, name: "file\(index)", size: String(size)) }
        XCTAssertFalse(engine.hasFailed); XCTAssertEqual(count, 3)
        offer(engine, name: "one-more-byte", size: "1")
        XCTAssertTrue(engine.hasFailed); XCTAssertEqual(count, 3)
        XCTAssertEqual(final?.failureCode, "batch-size-limit")
    }
    func testFileCountLimitRemainsIndependentOfByteLimit() {
        let engine = ZModemTransfer(); var count = 0, final: ZTransferDiagnostic?
        engine.onDiagnostic = { final = $0 }
        engine.onEvent = { if case .offer = $0 { count += 1; engine.skipDownload() } }
        engine.consume(ZCodec.header(ZHeader(.rqinit)))
        for index in 0..<256 { offer(engine, name: "empty\(index)", size: "0") }
        XCTAssertFalse(engine.hasFailed); XCTAssertEqual(count, 256)
        offer(engine, name: "extra", size: "0")
        XCTAssertEqual(final?.failureCode, "file-count-limit")
    }
}
