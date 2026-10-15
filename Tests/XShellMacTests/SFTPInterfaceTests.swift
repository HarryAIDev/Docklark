import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SFTPInterfaceTests: XCTestCase {
    private final class Session: SFTPBrowserSession {
        let id = UUID(), inputGeneration = UUID()
        let canOpenSFTP = true
        let endpointLabel = "offline@192.0.2.10:22"
        let sftpEndpoint: SFTPEndpoint? = nil
        let auxiliaryUnavailableReason: String? = "离线界面验证"
    }
    private func entries() -> [SFTPEntry] {
        [.init(name: "目录", attributes: .init(permissions: 0o40700)),
         .init(name: "a.txt", attributes: .init(size: 123, permissions: 0o100600)),
         .init(name: "中文.zip", attributes: .init(size: 12_345_678, permissions: 0o100600))]
    }
    private func invoke(_ title: String, menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.items.first { $0.title == title })
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
    }
    func testContextMenuPreservesMultiSelectionAndChangesToClickedItem() throws {
        _ = NSApplication.shared
        for remote in [false, true] {
            let pane = SFTPFilePane(remote: remote, path: "/test", dragIdentity: UUID())
            pane.show(path: "/test", entries: entries()); pane.table.selectRowIndexes(IndexSet([1, 2]), byExtendingSelection: false)
            var transferred: [String] = [], navigated: String?
            pane.onTransfer = { transferred = $0.map(\.name) }; pane.onNavigate = { navigated = $0 }
            let multiple = pane.makeContextMenu(row: 2)
            try invoke(remote ? L10n.text("sftp_file_pane.download_selected_2") : L10n.text("sftp_file_pane.upload_selected_2"), menu: multiple)
            XCTAssertEqual(Set(transferred), Set(["a.txt", "中文.zip"]))
            XCTAssertFalse(try XCTUnwrap(multiple.items.first { $0.title == L10n.text("sftp_file_pane.rename") }).isEnabled)
            let directory = pane.makeContextMenu(row: 0)
            XCTAssertEqual(pane.table.selectedRowIndexes, IndexSet(integer: 0))
            try invoke(L10n.text("sftp_file_pane.open_folder"), menu: directory); XCTAssertEqual(navigated, "/test/目录")
            let empty = pane.makeContextMenu(row: -1)
            XCTAssertTrue(pane.selectedEntries.isEmpty)
            XCTAssertFalse(try XCTUnwrap(empty.items.first { $0.title == (remote ? L10n.text("sftp_file_pane.download_selected_2") : L10n.text("sftp_file_pane.upload_selected_2")) }).isEnabled)
            XCTAssertTrue(try XCTUnwrap(empty.items.first { $0.title == L10n.text("sftp_file_pane.new_folder") }).isEnabled)
        }
    }
    func testContextMenuRechecksBusyMutationAndListingIdentity() throws {
        _ = NSApplication.shared
        let pane = SFTPFilePane(remote: true, path: "/test", dragIdentity: UUID())
        pane.show(path: "/test", entries: entries())
        var deletes = 0, transfers = 0
        pane.onDelete = { _ in deletes += 1 }; pane.onTransfer = { _ in transfers += 1 }
        let menu = pane.makeContextMenu(row: 1)
        pane.mayMutate = false; try invoke(L10n.text("common.delete_2"), menu: menu); XCTAssertEqual(deletes, 0)
        pane.busy = true; try invoke(L10n.text("sftp_file_pane.download_selected_2"), menu: menu); XCTAssertEqual(transfers, 0)
        pane.busy = false; pane.show(path: "/other", entries: entries())
        try invoke(L10n.text("sftp_file_pane.download_selected_2"), menu: menu); XCTAssertEqual(transfers, 0)
        pane.available = false
        XCTAssertTrue(pane.makeContextMenu(row: 1).items.filter { !$0.isSeparatorItem }.allSatisfy { !$0.isEnabled })
    }
    func testConcurrencyDefaultsPersistenceAndWindowLayout() async throws {
        _ = NSApplication.shared
        let suite = "Docklark.SFTP.UI.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = Session(), browser = SFTPBrowserWindowController(session: session, defaults: defaults)
        defer { browser.window?.close() }
        XCTAssertEqual(browser.maxConcurrentFiles, 3)
        browser.concurrencyButton.selectItem(at: 4)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(browser.concurrencyButton.action), to: browser.concurrencyButton.target, from: browser.concurrencyButton))
        XCTAssertEqual(browser.maxConcurrentFiles, 5)
        let second = SFTPBrowserWindowController(session: session, defaults: defaults)
        defer { second.window?.close() }; XCTAssertEqual(second.maxConcurrentFiles, 5)
        let window = try XCTUnwrap(browser.window), root = try XCTUnwrap(window.contentView)
        let panes = descendants(root).compactMap { $0 as? SFTPFilePane }
        for pane in panes { pane.show(path: pane.remote ? "/srv/releases" : "/Users/demo/Desktop", entries: entries()) }
        browser.showWindow(nil)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: theme)
            window.setContentSize(NSSize(width: 1180, height: 740)); root.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100)); root.displayIfNeeded()
            XCTAssertFalse(root.hasAmbiguousLayout)
            let button = browser.concurrencyButton.convert(browser.concurrencyButton.bounds, to: root)
            XCTAssertGreaterThanOrEqual(button.minX, 0); XCTAssertLessThanOrEqual(button.maxX, root.bounds.maxX)
            try capture(root, name: "sftp-\(theme == .aqua ? "light" : "dark").png")
        }
        defaults.set(99, forKey: "Docklark.SFTP.MaxConcurrentFiles")
        let invalid = SFTPBrowserWindowController(session: session, defaults: defaults)
        defer { invalid.window?.close() }; XCTAssertEqual(invalid.maxConcurrentFiles, 3)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func testCompletedPreviewKeepsAverageSpeedAndResolvedDestination() async throws {
        _ = NSApplication.shared
        let session = Session(), browser = SFTPBrowserWindowController(session: session)
        defer { browser.window?.close() }
        browser.showOfflinePreview()
        let root = try XCTUnwrap(browser.window?.contentView)
        let table = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTableView }.first {
            $0.tableColumns.contains { $0.identifier.rawValue == "speed" }
        })
        let speedColumn = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "speed" })
        func speed() -> String? { (browser.tableView(table, viewFor: speedColumn, row: 0) as? NSTextField)?.stringValue }
        let completedSpeed = try XCTUnwrap(speed())
        XCTAssertTrue(completedSpeed.hasSuffix("/s")); XCTAssertNotEqual(completedSpeed, "—")
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(speed(), completedSpeed)
        let detailColumn = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "detail" })
        let result = browser.tableView(table, viewFor: detailColumn, row: 0) as? NSTextField
        XCTAssertTrue(result?.stringValue.contains("server-logs(1).tar.gz") == true)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            browser.window?.appearance = NSAppearance(named: theme)
            root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
            try capture(root, name: "sftp-speed-\(theme == .aqua ? "light" : "dark").png")
        }
    }
    private func capture(_ view: NSView, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] else { return }
        let window = try XCTUnwrap(view.window)
        let url = URL(fileURLWithPath: directory); try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Native controls are compositor-backed and cannot be verified with cacheDisplay.
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.appendingPathComponent(name).path]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }
}
