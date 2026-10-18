import XCTest
@testable import SessionCore

/// Explicitly opt in with an already-authenticated, user-authorized SSH master.
/// No password, key, or remote target is embedded in this test.
final class SFTPLiveAcceptanceTests: XCTestCase {
    func testRealServerRoundtripCollisionAndCancelledUploadCleanup() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["DOCKLARK_LIVE_SFTP"] == "1", let socket = env["DOCKLARK_LIVE_SOCKET"],
              let host = env["DOCKLARK_LIVE_HOST"], let user = env["DOCKLARK_LIVE_USER"] else {
            throw XCTSkip("opt-in real SSH/SFTP acceptance using a caller-owned authenticated master")
        }
        let endpoint = try SFTPEndpoint(generation: UUID(), socketPath: socket, host: host, port: 22, username: user)
        let client = try SFTPClient(endpoint: endpoint, cancellation: SFTPCancellation())
        defer { client.close() }
        let remote = "/tmp/docklark-sftp-acceptance-" + UUID().uuidString
        try client.makeDirectory(remote)
        defer {
            if let listing = try? client.listDirectory(remote) {
                for entry in listing.entries where entry.attributes.kind == .file {
                    if let path = try? SFTPPath.join(remote, entry.name) { try? client.remove(path, isDirectory: false) }
                }
            }
            try? client.remove(remote, isDirectory: true)
        }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: local) }
        let bytes = Data((0..<(2 * 1024 * 1024 + 33)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        let source = local.appendingPathComponent("中文 sample.bin")
        try bytes.write(to: source)
        try client.upload(source, to: remote)
        try client.upload(source, to: remote) // Numbered sibling, never overwrite.
        let listing = try client.listDirectory(remote)
        XCTAssertEqual(listing.entries.count, 2)
        let downloads = local.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)
        try client.download(try SFTPPath.join(remote, source.lastPathComponent), to: downloads)
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent(source.lastPathComponent)), bytes)
        let large = local.appendingPathComponent("cancelled.bin")
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 32 * 1024 * 1024); try handle.close()
        let token = SFTPCancellation(), upload = try SFTPClient(endpoint: endpoint, cancellation: token)
        defer { upload.close() }
        XCTAssertThrowsError(try upload.upload(large, to: remote) { progress in
            if progress.completedBytes >= 512 * 1024 { token.cancel() }
        }) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
        XCTAssertTrue(upload.temporaryFileIssues.isEmpty)
        let after = try client.listDirectory(remote)
        XCTAssertEqual(Set(after.entries.map(\.name)), Set(listing.entries.map(\.name)))
        XCTAssertFalse(after.entries.contains { $0.name.hasPrefix(".docklark-") || $0.name == "cancelled.bin" })
    }
}
