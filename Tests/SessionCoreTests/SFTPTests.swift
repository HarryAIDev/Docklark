import Foundation
import XCTest
@testable import SessionCore

final class SFTPTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkSFTP-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func endpoint(_ path: String = "/tmp/docklark-test/m-test", host: String = "example.test", user: String = "user", port: Int = 22) throws -> SFTPEndpoint {
        try SFTPEndpoint(generation: UUID(), socketPath: path, host: host, port: port, username: user)
    }
    func testEndpointFailsClosedAndUsesSubsystemWithoutShell() throws {
        let arguments = try endpoint().arguments
        for option in ["ProxyCommand=/usr/bin/false", "BatchMode=yes", "ControlMaster=no", "ControlPersist=no", "ForwardAgent=no", "StrictHostKeyChecking=yes"] { XCTAssertTrue(arguments.contains(option)) }
        XCTAssertTrue(arguments.contains("-s")); XCTAssertEqual(arguments.suffix(3), ["--", "example.test", "sftp"])
        XCTAssertEqual(Array(arguments.prefix(2)), ["-F", "/dev/null"])
        XCTAssertFalse(arguments.contains("sh")); XCTAssertFalse(arguments.contains("scp"))
    }
    func testEndpointRejectsUnsafeSocketsHostsUsersAndPorts() {
        for path in ["/tmp/other/socket", "/tmp/docklark-test/%C", "/tmp/docklark-test/../x", "/tmp/docklark-" + String(repeating: "x", count: 90) + "/m"] { XCTAssertThrowsError(try endpoint(path)) }
        for host in ["-bad", "host;touch /tmp/a", "example\n.test", ""] { XCTAssertThrowsError(try endpoint(host: host)) }
        for user in ["-oProxyCommand=x", "a b", "a\n"] { XCTAssertThrowsError(try endpoint(user: user)) }
        for port in [0, -1, 65536] { XCTAssertThrowsError(try endpoint(port: port)) }
    }
    func testUTF8NamesRemainLiteralIncludingQuotesGlobsAndNewlines() throws {
        let name = "中文 ' \" $HOME * ? [x] \\ \n.txt"
        XCTAssertEqual(try SFTPPath.join("/home", name), "/home/" + name)
        XCTAssertNoThrow(try SFTPPath.validateName(name))
        XCTAssertFalse(SFTPPath.display(name).contains("\n"))
    }
    func testNamesRejectTraversalNULAndOversize() {
        for name in ["", ".", "..", "a/b", "a\0b", String(repeating: "x", count: 256)] { XCTAssertThrowsError(try SFTPPath.validateName(name)) }
        XCTAssertEqual(SFTPPath.parent("/"), "/"); XCTAssertEqual(SFTPPath.parent("/one/two"), "/one")
    }
    func testWireHandles64BitOffsetsAndRejectsTruncation() throws {
        let value = UInt64.max - 7; var reader = SFTPReader(SFTPWire.uint64(value))
        XCTAssertEqual(try reader.uint64(), value); XCTAssertNoThrow(try reader.end())
        for length in 0..<8 { var short = SFTPReader(Data(repeating: 0, count: length)); XCTAssertThrowsError(try short.uint64()) }
        var bad = SFTPReader(SFTPWire.uint32(UInt32.max)); XCTAssertThrowsError(try bad.data())
        XCTAssertThrowsError(try SFTPWire.frame(Data(repeating: 0, count: SFTPWire.maximumPacket + 1)))
    }
    func testAttributesRejectUnknownFlagsAndExcessiveExtensions() {
        var unknown = SFTPReader(SFTPWire.uint32(0x10)); XCTAssertThrowsError(try unknown.attributes())
        var extensions = SFTPReader(SFTPWire.uint32(0x80000000) + SFTPWire.uint32(1025)); XCTAssertThrowsError(try extensions.attributes())
    }
    func testVersionMismatchClosesChannel() {
        let peer = SFTPTestServer(); peer.transform = { _ in Data([2]) + SFTPWire.uint32(6) }
        XCTAssertThrowsError(try SFTPClient(transport: peer)); XCTAssertTrue(peer.closed)
    }
    func testUnexpectedResponseIDAndSuccessWithWrongTypeAreRejected() throws {
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        peer.transform = { data in var result = data; result[4] ^= 1; return result }
        XCTAssertThrowsError(try client.realPath("."))
        peer.transform = { data in Data([101]) + data.subdata(in: 1..<5) + SFTPWire.uint32(0) + SFTPWire.string("") + SFTPWire.string("") }
        XCTAssertThrowsError(try client.realPath("."))
    }
    func testDirectoryListingUsesBinaryNamesNotLongNameParsing() throws {
        let peer = SFTPTestServer(); let name = "中文 'a\n[1].txt"; peer.nodes["/home/" + name] = .init(data: Data([7]))
        let client = try SFTPClient(transport: peer), listing = try client.listDirectory(".")
        XCTAssertEqual(listing.path, "/home"); XCTAssertEqual(listing.entries.map(\.name), [name]); XCTAssertTrue(peer.handles.isEmpty)
    }
    func testUnsafeRemoteNameAndInvalidUTF8AreRejected() throws {
        for data in [Data("../escape".utf8), Data([255])] {
            let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
            peer.transform = { message in
                guard message.first == 104, peer.types.last == 12 else { return message }
                return Data(message.prefix(5)) + SFTPWire.uint32(1) + SFTPWire.string(data) + SFTPWire.string("") + SFTPWire.uint32(0)
            }
            XCTAssertThrowsError(try client.listDirectory(".")); XCTAssertTrue(peer.handles.isEmpty)
        }
    }
    func testUploadFileStreamsAndPublishesOnlyAfterClose() throws {
        let root = try temporary(), source = root.appendingPathComponent("file '中文.bin")
        let bytes = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) }); try bytes.write(to: source)
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        try client.upload(source, to: "/home")
        XCTAssertEqual(peer.nodes["/home/" + source.lastPathComponent]?.data, bytes)
        XCTAssertEqual(peer.writeCount, 4); XCTAssertFalse(peer.nodes.keys.contains { $0.hasSuffix(".part") })
        XCTAssertTrue(peer.handles.isEmpty); XCTAssertEqual(peer.types.last, 18)
    }
    func testDownloadFileAcceptsShortReadsAndPreservesBytes() throws {
        let root = try temporary(), peer = SFTPTestServer(); peer.shortRead = true
        let bytes = Data((0..<121).map { UInt8($0) }); peer.nodes["/home/中文.txt"] = .init(data: bytes)
        let client = try SFTPClient(transport: peer); try client.download("/home/中文.txt", to: root)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("中文.txt")), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["中文.txt"])
        XCTAssertTrue(peer.handles.isEmpty)
    }
    func testEmptyFileRoundTrip() throws {
        let root = try temporary(), output = try temporary(), peer = SFTPTestServer()
        let source = root.appendingPathComponent("empty"); try Data().write(to: source)
        let client = try SFTPClient(transport: peer); try client.upload(source, to: "/home"); try client.download("/home/empty", to: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("empty")), Data()); XCTAssertEqual(peer.writeCount, 0)
    }
    func testFolderRoundTripIncludesHiddenAndEmptyDirectories() throws {
        let root = try temporary(), output = try temporary(), folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(".hidden"))
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        try client.upload(folder, to: "/home"); try client.download("/home/folder", to: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("folder/.hidden")), Data([1, 2, 3]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("folder/empty").path))
    }
    func testUploadCollisionNeverModifiesExistingTarget() throws {
        let root = try temporary(), source = root.appendingPathComponent("a"); try Data([9]).write(to: source)
        let peer = SFTPTestServer(); peer.nodes["/home/a"] = .init(data: Data([1]))
        let client = try SFTPClient(transport: peer); try client.upload(source, to: "/home")
        XCTAssertEqual(peer.nodes["/home/a"]?.data, Data([1]))
        XCTAssertEqual(peer.nodes["/home/a(1)"]?.data, Data([9]))
    }
    func testDownloadCollisionNeverOverwritesOrMerges() throws {
        let root = try temporary(), existing = root.appendingPathComponent("a"); try Data([9]).write(to: existing)
        let peer = SFTPTestServer(); peer.nodes["/home/a"] = .init(data: Data([1]))
        let client = try SFTPClient(transport: peer); try client.download("/home/a", to: root)
        XCTAssertEqual(try Data(contentsOf: existing), Data([9]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a(1)")), Data([1]))
    }
    func testLocalSymlinkRejectsWholeFolderBeforeRemoteWrites() throws {
        let root = try temporary(), folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "/etc/passwd")
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        XCTAssertThrowsError(try client.upload(folder, to: "/home")); XCTAssertNil(peer.nodes["/home/folder"]); XCTAssertEqual(peer.writeCount, 0)
    }
    func testRemoteSymlinkRejectsWholeFolderBeforeLocalWrites() throws {
        let root = try temporary(), peer = SFTPTestServer()
        peer.nodes["/home/folder"] = .init(mode: 0o40700); peer.nodes["/home/folder/link"] = .init(mode: 0o120777)
        let client = try SFTPClient(transport: peer)
        XCTAssertThrowsError(try client.download("/home/folder", to: root)); XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
    func testFailedUploadDoesNotPublishAndAttemptsStagingCleanup() throws {
        let root = try temporary(), source = root.appendingPathComponent("a"); try Data(repeating: 8, count: 70_000).write(to: source)
        let peer = SFTPTestServer(); peer.failWriteAt = 2
        let client = try SFTPClient(transport: peer); XCTAssertThrowsError(try client.upload(source, to: "/home"))
        XCTAssertNil(peer.nodes["/home/a"]); XCTAssertFalse(peer.nodes.keys.contains { $0.hasSuffix(".part") }); XCTAssertTrue(peer.handles.isEmpty)
    }
    func testCancelledUploadDoesNotPublishAndDoesNotReconnectForCleanup() throws {
        let root = try temporary(), source = root.appendingPathComponent("a"); try Data(repeating: 8, count: 70_000).write(to: source)
        let token = SFTPCancellation(), peer = SFTPTestServer(); peer.onWrite = { token.cancel() }
        let client = try SFTPClient(transport: peer, cancellation: token)
        XCTAssertThrowsError(try client.upload(source, to: "/home")); XCTAssertNil(peer.nodes["/home/a"])
        XCTAssertEqual(peer.types.filter { $0 == 1 }.count, 1); XCTAssertFalse(peer.types.contains(18))
    }
    func testChangedRemoteFileRejectsDownloadAndCleansLocalPart() throws {
        let root = try temporary(), peer = SFTPTestServer(); peer.nodes["/home/a"] = .init(data: Data([1, 2, 3]))
        peer.before = { type in if type == 5 { peer.nodes["/home/a"]?.modified = 2 } }
        let client = try SFTPClient(transport: peer)
        XCTAssertThrowsError(try client.download("/home/a", to: root)); XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
    func testLocalPinnedDirectoryCannotBeRedirectedByPathSwap() throws {
        let root = try temporary(), outside = try temporary(), original = root.appendingPathComponent("target"), moved = root.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        let directory = try SFTPLocalDirectory(url: original), download = try SFTPLocalDownload(directory: directory, name: "a")
        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.createSymbolicLink(atPath: original.path, withDestinationPath: outside.path)
        try download.write(Data([7])); try download.finish()
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("a")), Data([7]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }
    func testLocalPublishRaceNeverOverwrites() throws {
        let root = try temporary(), directory = try SFTPLocalDirectory(url: root)
        let download = try SFTPLocalDownload(directory: directory, name: "a"); try download.write(Data([1]))
        try Data([9]).write(to: root.appendingPathComponent("a")); XCTAssertThrowsError(try download.finish())
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a")), Data([9]))
    }
    func testLocalMutationRejectsTraversalAndNonEmptyDelete() throws {
        let root = try temporary(); try SFTPLocalBrowser.makeDirectory("folder", in: root)
        try Data([1]).write(to: root.appendingPathComponent("folder/a"))
        XCTAssertThrowsError(try SFTPLocalBrowser.remove("folder", isDirectory: true, in: root))
        XCTAssertThrowsError(try SFTPLocalBrowser.makeDirectory("../outside", in: root))
        try SFTPLocalBrowser.rename("a", to: "renamed", in: root.appendingPathComponent("folder"))
        XCTAssertEqual(try SFTPLocalBrowser.list(root.appendingPathComponent("folder")).map(\.name), ["renamed"])
    }
    func testRemoteMutationNeverOverwritesAndOnlyRemovesEmptyDirectories() throws {
        let peer = SFTPTestServer(), client = try SFTPClient(transport: peer)
        try client.makeDirectory("/home/new"); peer.nodes["/home/a"] = .init(); peer.nodes["/home/b"] = .init(data: Data([7]))
        XCTAssertThrowsError(try client.rename("/home/a", to: "/home/b")); XCTAssertEqual(peer.nodes["/home/b"]?.data, Data([7]))
        XCTAssertThrowsError(try client.remove("/home", isDirectory: true)); try client.remove("/home/new", isDirectory: true)
        XCTAssertNil(peer.nodes["/home/new"])
    }
    func testReadOffsetAboveFourGiBIsNotTruncated() throws {
        let peer = SFTPTestServer(); peer.nodes["/home/a"] = .init(data: Data([1]))
        let client = try SFTPClient(transport: peer), handle = try client.openRead("/home/a")
        XCTAssertThrowsError(try client.read(handle, offset: 1 << 40, count: 1)); XCTAssertEqual(peer.lastOffset, 1 << 40)
    }
    func testMenuAndToolbarShareSFTPAndPreserveZMODEM() {
        XCTAssertTrue(WorkspaceMenuSection.file.entries.contains(.command(.fileTransfer)))
        XCTAssertTrue(WorkspaceMenuSection.file.entries.contains(.command(.upload)))
        let items = WorkspaceToolbarDefinition.groups.flatMap { $0 }
        XCTAssertTrue(items.contains { $0.entry == .command(.fileTransfer) }); XCTAssertTrue(items.contains { $0.entry == .command(.upload) })
        XCTAssertTrue(items.allSatisfy { !$0.symbol.isEmpty })
        let shortcuts = WorkspaceMenuCommand.allCases.compactMap(\.shortcut)
        XCTAssertEqual(shortcuts.count, Set(shortcuts).count)
    }
    func testSameSizeLocalRewriteAbortsUpload() throws {
        let root = try temporary(), source = root.appendingPathComponent("a")
        try Data(repeating: 1, count: 70_000).write(to: source)
        let peer = SFTPTestServer(); var changed = false
        peer.onWrite = {
            if !changed { changed = true; try? Data(repeating: 2, count: 70_000).write(to: source) }
        }
        let client = try SFTPClient(transport: peer)
        XCTAssertThrowsError(try client.upload(source, to: "/home")); XCTAssertNil(peer.nodes["/home/a"])
    }
    func testEarlyRemoteEOFLeavesNoFinalOrPartialLocalFile() throws {
        let root = try temporary(), peer = SFTPTestServer(); peer.nodes["/home/a"] = .init(data: Data(repeating: 1, count: 100))
        peer.before = { type in if type == 5 { peer.nodes["/home/a"]?.data = Data([1]) } }
        let client = try SFTPClient(transport: peer)
        XCTAssertThrowsError(try client.download("/home/a", to: root))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
    func testCancellationBeforeLocalPublishLeavesNoFile() throws {
        let root = try temporary(), peer = SFTPTestServer(), token = SFTPCancellation()
        peer.nodes["/home/a"] = .init(data: Data([1]))
        peer.before = { type in if type == 5 { token.cancel() } }
        let client = try SFTPClient(transport: peer, cancellation: token)
        XCTAssertThrowsError(try client.download("/home/a", to: root))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
    func testLocalSymlinkDestinationIsNotTraversed() throws {
        let root = try temporary(), outside = try temporary(), link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: outside.path)
        let directory = try SFTPLocalDirectory(url: root)
        XCTAssertThrowsError(try directory.walk(["link"]))
        XCTAssertThrowsError(try SFTPLocalDownload(directory: directory, name: "link"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }
    func testDownloadHasPrivatePermissionsAndRepeatDirectoryReadsWork() throws {
        let root = try temporary(), peer = SFTPTestServer(); peer.nodes["/home/a"] = .init(data: Data([1]))
        let client = try SFTPClient(transport: peer); try client.download("/home/a", to: root)
        let directory = try SFTPLocalDirectory(url: root)
        XCTAssertEqual(try directory.attributes("a").permissions! & 0o777, 0o600)
        XCTAssertEqual(try directory.entries().map(\.name), ["a"])
        XCTAssertEqual(try directory.entries().map(\.name), ["a"])
    }

}
