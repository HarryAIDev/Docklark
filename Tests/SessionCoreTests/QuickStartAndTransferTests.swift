import Foundation
import XCTest
@testable import SessionCore

final class QuickStartAndTransferTests: XCTestCase {
    func testQuickAddressesIPv6AndMissingUsername() throws {
        let basic = try QuickConnectTarget(" alice@server.example:2222 ")
        XCTAssertEqual(basic.host, "server.example"); XCTAssertEqual(basic.port, 2222); XCTAssertEqual(basic.username, "alice")
        let ipv6 = try QuickConnectTarget("ssh://root@[2001:db8::1]:2200")
        XCTAssertEqual(ipv6.host, "2001:db8::1"); XCTAssertEqual(ipv6.port, 2200)
        XCTAssertEqual(try ipv6.profile().authenticationMethod, .password)
        XCTAssertFalse(try ipv6.profile().favorite)
        XCTAssertEqual(try QuickConnectTarget("server.example").port, 22)
        XCTAssertNil(try QuickConnectTarget("server.example").username)
        XCTAssertThrowsError(try QuickConnectTarget("server.example").profile())
        XCTAssertEqual(try QuickConnectTarget("server.example").profile(username: "bob").username, "bob")
        XCTAssertEqual(try QuickConnectTarget("2001:db8::2").host, "2001:db8::2")
        XCTAssertEqual(try QuickConnectTarget("ssh://%61lice@server.example").username, "alice")
        let long = try QuickConnectTarget("\(String(repeating: "u", count: 240))@example.invalid").profile()
        XCTAssertLessThanOrEqual(long.name.utf8.count, 256); XCTAssertEqual(long.username.count, 240)
    }
    func testRejectsCredentialsCommandsPathsAndInvalidPorts() {
        for text in ["ssh://root:secret@host", "ssh://root%3Asecret@host", "ssh root@host", "ssh://host/path",
                     "user@host?command=ls", "user@host#fragment", "user@host:0", "user@host:65536", "user@host:",
                     "@host", "user@@host", "root@[::1", "root@[127.0.0.1]", "root@host;pwd", "-oProxyCommand=x",
                     "ssh://%0Auser@host", "ssh://", "https://host", "host\nwhoami"] {
            XCTAssertThrowsError(try QuickConnectTarget(text), text)
        }
    }
    func testRecentOrderingReconciliationFavoritesAndBoundedPersistence() throws {
        var catalog = Catalog()
        let a = ConnectionProfile(name: "A", host: "a.invalid", username: "u")
        var b = ConnectionProfile(name: "B", host: "b.invalid", username: "u")
        catalog.connections = [a, b]
        var recent = RecentConnections()
        XCTAssertEqual(recent.profiles(in: catalog).map(\.name), ["A", "B"])
        recent.record(a, catalog: catalog); recent.record(b, catalog: catalog); recent.record(b, catalog: catalog)
        XCTAssertEqual(recent.entries.count, 2); XCTAssertEqual(recent.profiles(in: catalog).map(\.name), ["B", "A"])
        b.name = "改名"; catalog.connections = [b]
        recent.reconcile(with: catalog)
        XCTAssertEqual(recent.entries, [.saved(b.id)]); XCTAssertEqual(recent.profiles(in: catalog).first?.name, "改名")
        for index in 0..<70 { recent.record(try QuickConnectTarget("u@host\(index).invalid").profile(), catalog: catalog) }
        XCTAssertEqual(recent.entries.count, 50); XCTAssertEqual(recent.profiles(in: catalog).count, 10)
        XCTAssertEqual(recent.profiles(in: catalog).first?.host, "host69.invalid")
        let encoded = try JSONEncoder().encode(recent)
        XCTAssertEqual(try JSONDecoder().decode(RecentConnections.self, from: encoded), recent)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("password"))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("identityFile"))
    }
    func testLegacyCatalogAndColorSchemeRoundTrip() throws {
        let profile = ConnectionProfile(name: "旧连接", host: "example.invalid", username: "u")
        let old = try JSONEncoder().encode(profile)
        XCTAssertNil(try JSONDecoder().decode(ConnectionProfile.self, from: old).terminalColorScheme)
        var edited = profile; edited.terminalColorScheme = .light
        XCTAssertEqual(try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(edited)), edited)
        XCTAssertEqual(edited.credentialAccount, profile.credentialAccount)
    }
    func testTransferRateResetsPerFileAndEmptyFileCompletes() {
        var state = TransferPresentation()
        state.consume(.started(upload: false), at: 0)
        state.consume(.offer(ZOffer(name: "one", size: 200)), at: 1)
        state.consume(.progress(name: "one", bytes: 100, total: 200), at: 2)
        XCTAssertEqual(state.bytesPerSecond, 100, accuracy: 0.01); XCTAssertEqual(state.fraction, 0.5)
        state.consume(.progress(name: "one", bytes: 200, total: 200), at: 3)
        state.consume(.progress(name: "one", bytes: 100, total: 200), at: 4)
        XCTAssertEqual(state.bytesPerSecond, 0); XCTAssertEqual(state.fraction, 0.5)
        state.consume(.progress(name: "one", bytes: 200, total: 200), at: 5)
        XCTAssertEqual(state.bytesPerSecond, 100, accuracy: 0.01)
        state.consume(.offer(ZOffer(name: "empty", size: 0)), at: 6)
        state.consume(.progress(name: "empty", bytes: 0, total: 0), at: 6)
        XCTAssertEqual(state.fraction, 1); XCTAssertEqual(state.bytesPerSecond, 0)
        state.consume(.completed(files: 3, skipped: 0), at: 7)
        XCTAssertTrue(state.mayAutoClose)
        state.consume(.completionNotice("结束确认不完整"), at: 7)
        XCTAssertFalse(state.mayAutoClose); XCTAssertEqual(state.phase, .completed)
    }
    func testTransferFailureCancellationInterruptionAndNextBatch() {
        var state = TransferPresentation(); state.consume(.started(upload: true), at: 0)
        state.localDirectory = URL(fileURLWithPath: "/tmp")
        state.consume(.failed("写入失败"), at: 2); state.interrupt("进程退出")
        XCTAssertEqual(state.phase, .failed); XCTAssertEqual(state.message, "写入失败")
        let old = state.batchID; state.consume(.started(upload: true), at: 3)
        XCTAssertNotEqual(old, state.batchID); XCTAssertNil(state.localDirectory)
        state.cancel(); state.consume(.failed("已取消"), at: 4)
        XCTAssertEqual(state.phase, .cancelled); XCTAssertFalse(state.isActive)
        state.consume(.started(upload: false), at: 5); state.interrupt("连接丢失")
        XCTAssertEqual(state.phase, .interrupted); XCTAssertFalse(state.mayAutoClose)
    }
    func testUploadFolderMetadataFollowsPeerSkippingSameNamedFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = ["first", "second"].map { directory.appendingPathComponent($0).appendingPathComponent("same.bin") }
        for url in urls {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: url)
        }
        let transfer = ZModemTransfer()
        try transfer.prepareUpload(try urls.map { try UploadFile(url: $0) })
        XCTAssertNil(transfer.currentUploadURL)
        transfer.consume(ZCodec.header(ZHeader(.rinit)))
        XCTAssertEqual(transfer.currentUploadURL, urls[0])
        transfer.consume(ZCodec.header(ZHeader(.skip)))
        XCTAssertEqual(transfer.currentUploadURL, urls[1])
        transfer.cancel(); XCTAssertNil(transfer.currentUploadURL)
    }
}
