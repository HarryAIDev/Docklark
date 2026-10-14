import Foundation
import XCTest
@testable import SessionCore

final class SFTPPipelineTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    func testUploadAndDownloadUseBoundedWindowsAndMatchOutOfOrderReplies() throws {
        let source = try temporary().appendingPathComponent("流水线.bin"), destination = try temporary()
        let bytes = Data((0..<(3 * 1024 * 1024 + 113)).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        try bytes.write(to: source)
        let peer = SFTPTestServer(); peer.reverseReplies = true
        let client = try SFTPClient(transport: peer); defer { client.close() }
        try client.upload(source, to: "/home")
        XCTAssertEqual(peer.maximumOutstanding, 64)
        XCTAssertEqual(peer.nodes["/home/流水线.bin"]?.data, bytes)
        try client.download("/home/流水线.bin", to: destination)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(source.lastPathComponent)), bytes)
        XCTAssertEqual(peer.maximumOutstanding, 64)
        XCTAssertTrue(peer.handles.isEmpty)
    }
    func testShortOutOfOrderReadsFillGapsWithoutDroppingWindowSlots() throws {
        let destination = try temporary(), peer = SFTPTestServer()
        let bytes = Data((0..<(2 * 1024 * 1024 + 17)).map { UInt8(truncatingIfNeeded: $0) })
        peer.nodes["/home/a"] = .init(data: bytes)
        peer.shortRead = true; peer.shortReadSize = 997; peer.reverseReplies = true
        let client = try SFTPClient(transport: peer); defer { client.close() }
        try client.download("/home/a", to: destination)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("a")), bytes)
        XCTAssertEqual(peer.maximumOutstanding, 64)
    }
    func testUnknownPipelineReplyStopsChannelAndNeverPublishesDownload() throws {
        let destination = try temporary(), peer = SFTPTestServer()
        peer.nodes["/home/a"] = .init(data: Data(repeating: 9, count: 100_000))
        peer.transform = { packet in
            guard packet.first == 103 else { return packet }
            var packet = packet; packet[1] ^= 0x40; return packet
        }
        let client = try SFTPClient(transport: peer)
        XCTAssertThrowsError(try client.download("/home/a", to: destination)) { XCTAssertEqual($0 as? SFTPError, .invalidPacket) }
        XCTAssertTrue(peer.closed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }
    func testRemoteWriteFailureDrainsRepliesBeforeStagingCleanup() throws {
        let source = try temporary().appendingPathComponent("a"), peer = SFTPTestServer()
        try Data(repeating: 4, count: 3 * 1024 * 1024).write(to: source)
        peer.failWriteAt = 2; peer.reverseReplies = true
        let client = try SFTPClient(transport: peer); defer { client.close() }
        XCTAssertThrowsError(try client.upload(source, to: "/home"))
        XCTAssertFalse(peer.closed)
        XCTAssertFalse(peer.nodes.keys.contains { $0.hasSuffix(".part") || $0 == "/home/a" })
        XCTAssertTrue(peer.handles.isEmpty)
    }
    func testDuplexPumpDrainsBackpressureAndLargeStderr() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { throw XCTSkip("Python peer unavailable") }
        let script = """
        import sys, struct
        def read(n):
            result = b''
            while len(result) < n:
                part = sys.stdin.buffer.read(n - len(result))
                if not part: sys.exit(1)
                result += part
            return result
        for _ in range(96):
            n = struct.unpack('>I', read(4))[0]
            payload = read(n)
            sys.stderr.buffer.write(b'e' * 8192); sys.stderr.buffer.flush()
            sys.stdout.buffer.write(struct.pack('>I', len(payload)) + payload)
            sys.stdout.buffer.flush()
        """
        let transport = try SFTPProcessTransport(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script],
                                                 cancellation: SFTPCancellation(), timeout: 5)
        defer { transport.close() }
        var issued: UInt32 = 0, received = Set<UInt32>(), pending = Set<UInt32>()
        try transport.pipeline(nextRequest: {
            guard issued < 96, pending.count < 64 else { return nil }
            issued += 1; pending.insert(issued)
            return SFTPWire.uint32(issued) + Data(repeating: UInt8(truncatingIfNeeded: issued), count: 65_536)
        }, onResponse: { packet in
            var reader = SFTPReader(packet); let id = try reader.uint32()
            XCTAssertTrue(pending.remove(id) != nil); XCTAssertTrue(received.insert(id).inserted)
            XCTAssertEqual(packet.count, 65_540)
            XCTAssertTrue(packet.dropFirst(4).allSatisfy { $0 == UInt8(truncatingIfNeeded: id) })
        }, isComplete: { received.count == 96 })
        XCTAssertEqual(issued, 96); XCTAssertTrue(pending.isEmpty)
    }
    func testPipelineTimeoutAndCancellationRemainBounded() throws {
        for cancel in [false, true] {
            let token = SFTPCancellation()
            let transport = try SFTPProcessTransport(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 2"],
                                                     cancellation: token, timeout: cancel ? 1 : 0.1)
            defer { transport.close() }
            if cancel { DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { token.cancel() } }
            var sent = false
            XCTAssertThrowsError(try transport.pipeline(nextRequest: {
                guard !sent else { return nil }; sent = true; return Data([1])
            }, onResponse: { _ in XCTFail("Unexpected response") }, isComplete: { false })) {
                XCTAssertEqual($0 as? SFTPError, cancel ? .cancelled : .timeout)
            }
        }
    }
}
