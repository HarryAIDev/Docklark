import XCTest
@testable import SessionCore

/// Explicitly opt in with an already-authenticated, user-authorized SSH master.
/// No password, key, or remote target is embedded in this test.
final class SFTPLiveAcceptanceTests: XCTestCase {
    func testRawNamesOnRealServerAndOriginalDirectoryReadOnly() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["DOCKLARK_LIVE_SFTP"] == "1", let socket = env["DOCKLARK_LIVE_SOCKET"],
              let host = env["DOCKLARK_LIVE_HOST"], let user = env["DOCKLARK_LIVE_USER"] else {
            throw XCTSkip("opt-in byte-name acceptance using an authenticated master and an isolated temporary directory")
        }
        let endpoint = try SFTPEndpoint(generation: UUID(), socketPath: socket, host: host, port: 22, username: user)
        let client = try SFTPClient(endpoint: endpoint, cancellation: SFTPCancellation()); defer { client.close() }
        if let path = env["DOCKLARK_LIVE_READ_DIRECTORY"] {
            let listing = try client.listDirectory(path)
            XCTAssertFalse(listing.entries.isEmpty)
            print("SFTP_READ_ONLY_ACCEPTANCE entries=\(listing.entries.count) non_utf8=\(listing.entries.filter { $0.rawName.needsConversion }.count)")
        }
        let remote = SFTPRemotePath("/tmp/docklark-byte-name-acceptance-" + UUID().uuidString)
        try client.makeDirectory(remote)
        var created: [(SFTPRemotePath, Bool)] = [(remote, true)]
        defer {
            for (path, directory) in created.reversed() {
                do { try client.remove(path, isDirectory: directory) }
                catch let error as SFTPError where error.isMissing { }
                catch { XCTFail("Temporary byte-name fixture cleanup failed: \(type(of: error))") }
            }
        }
        let name = SFTPName(rawBytes: Data([0x41, 0xC5, 0xA4, 0xB3, 0x31, 0x7D]))
        let folder = try remote.appending(name), file = try folder.appending(SFTPName(rawBytes: Data([0xFF, 0x2E, 0x62, 0x69, 0x6E])))
        try client.makeDirectory(folder); created.append((folder, true))
        let bytes = Data((0..<70_017).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        let handle = try client.createFile(file); created.append((file, false))
        do {
            for offset in stride(from: 0, to: bytes.count, by: SFTPWire.blockSize) {
                try client.write(handle, offset: UInt64(offset), data: bytes.subdata(in: offset..<min(bytes.count, offset + SFTPWire.blockSize)))
            }
            try client.closeHandle(handle)
        } catch { try? client.closeHandle(handle); throw error }
        XCTAssertEqual(try client.listDirectory(folder).entries.first?.rawName, file.lastName)
        XCTAssertEqual(try client.realPath(folder), folder)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: local) }
        try client.download(folder, to: local)
        XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent(name.localName + "/%FF.bin")), bytes)
        XCTAssertEqual(client.nameConversions.count, 2)
        let source = local.appendingPathComponent("normal.txt"); try Data([4, 5, 6]).write(to: source)
        try client.upload(source, to: folder); created.append((try folder.appending("normal.txt"), false))
        let renamed = try folder.appending("renamed.bin")
        try client.rename(file, to: renamed); created.append((renamed, false))
        XCTAssertEqual(try client.attributes(renamed).size, UInt64(bytes.count))
        try client.remove(renamed, isDirectory: false)
        print("SFTP_BYTE_NAME_ACCEPTANCE browse_upload_download_rename_delete=passed")
    }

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
