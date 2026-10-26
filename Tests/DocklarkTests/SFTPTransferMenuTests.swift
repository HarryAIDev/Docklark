import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class SFTPTransferMenuTests: XCTestCase {
    private final class Session: SFTPBrowserSession {
        let id = UUID()
        var inputGeneration = UUID()
        var canOpenSFTP = true
        let endpointLabel = "offline@preview.invalid:22"
        let sftpEndpoint: SFTPEndpoint? = nil
        let auxiliaryUnavailableReason: String? = nil
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func fixture() throws -> (Session, SFTPBrowserWindowController, NSTableView) {
        _ = NSApplication.shared
        let session = Session(), browser = SFTPBrowserWindowController(session: session)
        browser.transferPasteboard = NSPasteboard(name: .init("Docklark.TransferMenuTest." + UUID().uuidString))
        browser.showOfflinePreview()
        let table = try XCTUnwrap(descendants(try XCTUnwrap(browser.window?.contentView)).first { $0.identifier?.rawValue == "Docklark.SFTP.TransferQueue" } as? NSTableView)
        addTeardownBlock { @MainActor in browser.transferPasteboard.releaseGlobally(); browser.window?.close() }
        return (session, browser, table)
    }
    private func item(_ title: String, in menu: NSMenu) throws -> NSMenuItem { try XCTUnwrap(menu.items.first { $0.title == title }) }
    private func invoke(_ title: String, in menu: NSMenu) throws {
        let item = try item(title, in: menu)
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
    func testSelectionAndMenuActionsKeepTaskIdentityAfterEarlierRowIsRemoved() throws {
        let (session, browser, table) = try fixture(); _ = session
        table.selectRowIndexes(IndexSet([1, 2]), byExtendingSelection: false)
        let multiple = browser.makeTransferMenu(row: 2)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet([1, 2]))
        XCTAssertNil(multiple.items.first { $0.title == toolText("在 Finder 中显示下载文件", "Reveal download in Finder") })
        let waitingID = browser.transferRows[3].key
        let waitingMenu = browser.makeTransferMenu(row: 3)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 3))
        try invoke(toolText("移除已结束记录", "Remove finished records"), in: browser.makeTransferMenu(row: 0))
        XCTAssertEqual(browser.transferRows.count, 3)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try invoke(L10n.text("sftp_browser_window_controller.cancel_selected"), in: waitingMenu)
        XCTAssertTrue(browser.transferRows.first { $0.key == waitingID }?.values[2].contains(L10n.text("sftp.job.cancelled")) == true)
        XCTAssertTrue(browser.transferRows[0].values[2].contains(L10n.text("sftp.job.running")))
        let empty = browser.makeTransferMenu(row: -1)
        XCTAssertTrue(empty.items.isEmpty); XCTAssertTrue(table.selectedRowIndexes.isEmpty)
    }
    func testDisconnectedQueueKeepsLocalCopyAndRejectsCapturedRemoteAndRetryActions() throws {
        let (session, browser, _) = try fixture()
        let menu = browser.makeTransferMenu(row: 3), count = browser.transferRows.count
        session.inputGeneration = UUID()
        try invoke(L10n.text("sftp_browser_window_controller.cancel_selected"), in: menu)
        XCTAssertTrue(browser.transferRows.last?.values[2].contains(L10n.text("sftp.job.waiting")) == true)
        let disconnected = browser.makeTransferMenu(row: 0)
        XCTAssertFalse(try item(toolText("打开远端源目录", "Open remote source folder"), in: disconnected).isEnabled)
        try invoke(toolText("复制本地路径", "Copy local path"), in: disconnected)
        XCTAssertEqual(browser.transferPasteboard.string(forType: .string), "/Users/demo/Desktop/server-logs(1).tar.gz")
        XCTAssertEqual(browser.transferRows.count, count)
    }
    func testPathsUseActualDownloadResultAndPreserveRawRemoteBytes() throws {
        let raw = SFTPRemotePath(rawBytes: Data([47, 114, 97, 119, 47, 0xFF, 46, 108, 111, 103]))
        let target = URL(fileURLWithPath: "/tmp/downloads")
        let complete = SFTPTransferMenuPaths(request: .download(raw, target), completed: true, destinationPath: "/tmp/downloads/converted(1).log")
        XCTAssertEqual(complete.localFile?.path, "/tmp/downloads/converted(1).log")
        XCTAssertEqual(complete.localDirectory.path, target.path); XCTAssertEqual(complete.remoteCopy.rawBytes, raw.rawBytes)
        XCTAssertEqual(complete.remoteDirectory.rawBytes, Data("/raw".utf8))
        let pending = SFTPTransferMenuPaths(request: .download(raw, target), completed: false, destinationPath: "/tmp/downloads/partial.log")
        XCTAssertNil(pending.localFile); XCTAssertEqual(pending.localCopy, target)
        let upload = SFTPTransferMenuPaths(request: .upload(target.appendingPathComponent("source.txt"), raw), completed: true, destinationPath: "/not-an-actionable-display-string")
        XCTAssertEqual(upload.remoteDirectory.rawBytes, raw.rawBytes); XCTAssertEqual(upload.localFile?.lastPathComponent, "source.txt")
    }
    func testRealDownloadRenameFinderLocationAndRemoteNavigationSurvivePresentationChanges() async throws {
        let f = try TerminalFixture(); addTeardownBlock { await f.cleanup() }
        try await f.local(); let port = try f.startServer(forceCommand: false, sftp: true)
        try await Task.sleep(for: .milliseconds(180)); f.type(f.connectCommand(port: port))
        try await f.wait { f.session.state == .connected }
        let browser = SFTPBrowserWindowController(session: f.session)
        addTeardownBlock { @MainActor in browser.window?.close() }
        let source = f.directory.appendingPathComponent("remote/log.txt"), downloads = f.directory.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)
        try Data("downloaded".utf8).write(to: source)
        try Data("existing".utf8).write(to: downloads.appendingPathComponent("log.txt"))
        browser.present(); try await f.wait { !browser.remotePane.busy && !browser.localPane.busy }
        browser.localPane.onNavigate?(downloads.path); try await f.wait { browser.localPane.directory == downloads.path && !browser.localPane.busy }
        browser.remotePane.onDownload?([SFTPRemotePath(source.path)])
        try await f.wait { browser.transferRows.first?.values[2].contains(L10n.text("sftp.job.completed")) == true }
        var revealed: URL?, opened: URL?
        browser.revealTransferFile = { revealed = $0 }; browser.openTransferDirectory = { opened = $0 }
        let menu = browser.makeTransferMenu(row: 0)
        try invoke(toolText("在 Finder 中显示下载文件", "Reveal download in Finder"), in: menu)
        let result = try XCTUnwrap(revealed)
        XCTAssertNotEqual(result.lastPathComponent, "log.txt"); XCTAssertEqual(try Data(contentsOf: result), Data("downloaded".utf8))
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("log.txt")), Data("existing".utf8))
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        browser.embed(in: host, onDetach: {}); browser.setCompactQueueExpanded(true)
        try invoke(toolText("打开远端源目录", "Open remote source folder"), in: menu)
        try await f.wait { URL(fileURLWithPath: browser.remotePane.directory).resolvingSymlinksInPath() == source.deletingLastPathComponent().resolvingSymlinksInPath() && !browser.remotePane.busy }
        XCTAssertFalse(browser.compactQueueExpanded); XCTAssertTrue(browser.isEmbedded)
        browser.restoreWindow(); browser.present()
        try FileManager.default.removeItem(at: result)
        XCTAssertFalse(try item(toolText("在 Finder 中显示下载文件", "Reveal download in Finder"), in: browser.makeTransferMenu(row: 0)).isEnabled)
        try invoke(toolText("打开下载目标目录", "Open download folder"), in: browser.makeTransferMenu(row: 0))
        XCTAssertEqual(opened?.path, downloads.path)
        try invoke(toolText("移除已结束记录", "Remove finished records"), in: browser.makeTransferMenu(row: 0))
        XCTAssertTrue(browser.transferRows.isEmpty); XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}
