import Foundation
import XCTest
@testable import SessionCore

final class SFTPCopyAndTimingTests: XCTestCase {
    private final class Progress: @unchecked Sendable {
        let lock = NSLock()
        var value: SFTPProgress?
        func record(_ value: SFTPProgress) { lock.withLock { self.value = value } }
    }
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkCopy-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }; return root
    }
    func testNamesPreserveExtensionsAndContinueExistingNumbers() throws {
        for (name, directory, expected) in [("中文.txt", false, "中文(1).txt"),
            ("update.2.15.tar.gz", false, "update.2.15(1).tar.gz"), ("release.TAR.XZ", false, "release(1).TAR.XZ"),
            (".env", false, ".env(1)"), (".env.local", false, ".env(1).local"), (".tar.gz", false, ".tar(1).gz"), ("LICENSE", false, "LICENSE(1)"),
            ("folder.v1", true, "folder.v1(1)"), ("a(3).zip", false, "a(4).zip")] {
            XCTAssertEqual(try SFTPCopyName.candidate(name, directory: directory, attempt: 0), name)
            XCTAssertEqual(try SFTPCopyName.candidate(name, directory: directory, attempt: 1), expected)
        }
        XCTAssertThrowsError(try SFTPCopyName.candidate(String(repeating: "x", count: 255), directory: false, attempt: 1))
    }
    func testTimingExcludesWaitingAndFreezesAtCompletion() {
        var timing = SFTPTransferTiming()
        XCTAssertNil(timing.bytesPerSecond(bytes: 0, at: 99))
        timing.start(at: 100); timing.start(at: 105)
        XCTAssertEqual(timing.bytesPerSecond(bytes: 2_000, at: 102), 1_000)
        timing.finish(at: 104); timing.finish(at: 120)
        XCTAssertEqual(timing.bytesPerSecond(bytes: 2_000, at: 200), 500)
        XCTAssertEqual(timing.bytesPerSecond(bytes: 0, at: 200), 0)
        let retry = SFTPTransferTiming(); XCTAssertNil(retry.started)
    }
    func testUploadRaceRenamesStagingWithoutRetransmitting() throws {
        let root = try temporary(), source = root.appendingPathComponent("中文.tar.gz")
        let bytes = Data(repeating: 3, count: 70_000); try bytes.write(to: source)
        let peer = SFTPTestServer(), progress = Progress()
        peer.onWrite = {
            peer.nodes["/home/中文.tar.gz"] = .init(data: Data([9]))
            peer.nodes["/home/中文(1).tar.gz"] = .init(data: Data([8]))
        }
        peer.before = { type in
            if type == 18, peer.nodes["/home/中文(2).tar.gz"] == nil {
                peer.nodes["/home/中文(2).tar.gz"] = .init(data: Data([7]))
            }
        }
        let client = try SFTPClient(transport: peer)
        try client.upload(source, to: "/home", progress: progress.record)
        XCTAssertEqual(peer.nodes["/home/中文(3).tar.gz"]?.data, bytes)
        XCTAssertEqual(peer.nodes["/home/中文.tar.gz"]?.data, Data([9]))
        XCTAssertEqual(peer.nodes["/home/中文(1).tar.gz"]?.data, Data([8]))
        XCTAssertEqual(peer.nodes["/home/中文(2).tar.gz"]?.data, Data([7]))
        XCTAssertEqual(peer.writeCount, 3)
        XCTAssertFalse(peer.nodes.keys.contains { $0.hasSuffix(".part") })
        XCTAssertEqual(progress.lock.withLock { progress.value?.destinationPath }, "/home/中文(3).tar.gz")
    }
    func testDownloadRaceKeepsOriginalAndReportsFinalPath() throws {
        let root = try temporary(), peer = SFTPTestServer(), progress = Progress()
        let bytes = Data(repeating: 2, count: 70_000)
        peer.nodes["/home/release.zip"] = .init(data: bytes)
        peer.before = { type in
            if type == 5 { try? Data([9]).write(to: root.appendingPathComponent("release.zip")) }
        }
        let client = try SFTPClient(transport: peer)
        try client.download("/home/release.zip", to: root, progress: progress.record)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("release.zip")), Data([9]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("release(1).zip")), bytes)
        XCTAssertEqual(progress.lock.withLock { progress.value?.destinationPath }, root.appendingPathComponent("release(1).zip").path)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".part") })
    }
    func testFolderDuplicatesKeepSourceMappingHiddenFilesAndEmptyDirectories() throws {
        let root = try temporary(), output = try temporary(), folder = root.appendingPathComponent("目录.v1")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("空目录"), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(".hidden"))
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        try client.upload(folder, to: "/home")
        try client.upload(folder, to: "/home")
        XCTAssertEqual(peer.nodes["/home/目录.v1(1)/.hidden"]?.data, Data([1, 2, 3]))
        for _ in 0..<3 { try client.download("/home/目录.v1(1)", to: output) }
        for name in ["目录.v1(1)", "目录.v1(2)", "目录.v1(3)"] {
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(name + "/.hidden")), Data([1, 2, 3]))
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent(name + "/空目录").path))
        }
    }
    func testReservedTargetsAndTypeConflictsAdvanceNumbers() throws {
        let root = try temporary(), source = root.appendingPathComponent("a.txt")
        try Data([7]).write(to: source)
        let peer = SFTPTestServer(); peer.nodes["/home/a.txt"] = .init(mode: 0o40700)
        let client = try SFTPClient(transport: peer)
        let plan = try client.prepare(.upload(source, "/home")) { $0 != .remote("/home/a(1).txt") }
        let path = try client.transfer(try XCTUnwrap(plan.files.first), in: plan) { _ in }
        XCTAssertEqual(path, "/home/a(2).txt")
        XCTAssertEqual(peer.nodes[path]?.data, Data([7]))
        XCTAssertEqual(peer.nodes["/home/a.txt"]?.attributes.kind, .directory)
    }
}
