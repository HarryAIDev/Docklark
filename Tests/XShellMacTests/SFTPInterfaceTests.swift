import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SFTPInterfaceTests: XCTestCase {
    private final class Session: SFTPBrowserSession {
        let id = UUID(), inputGeneration = UUID()
        var canOpenSFTP = true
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
            for (size, name) in [(NSSize(width: 1180, height: 740), "default"), (NSSize(width: 980, height: 598), "minimum")] {
                window.setContentSize(size); root.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100)); root.displayIfNeeded()
                XCTAssertFalse(root.hasAmbiguousLayout)
                XCTAssertEqual(root.bounds.width, size.width, accuracy: 1)
                XCTAssertEqual(root.bounds.height, size.height, accuracy: 1)
                for control in descendants(root) where control is NSButton || control is NSTextField {
                    guard !control.isHiddenOrHasHiddenAncestor, control.enclosingScrollView == nil else { continue }
                    let rect = control.convert(control.bounds, to: root)
                    XCTAssertGreaterThanOrEqual(rect.minX, -1); XCTAssertLessThanOrEqual(rect.maxX, root.bounds.maxX + 1)
                    XCTAssertGreaterThanOrEqual(rect.minY, -1); XCTAssertLessThanOrEqual(rect.maxY, root.bounds.maxY + 1)
                }
                for pane in panes {
                    XCTAssertGreaterThan(pane.pathField.bounds.width, 140)
                    XCTAssertTrue(pane.directoryButton.isEnabled)
                }
                try capture(root, name: "sftp-\(name)-\(theme == .aqua ? "light" : "dark").png")
            }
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
        func speed() -> String? { (browser.tableView(table, viewFor: speedColumn, row: 0) as? SFTPQueueTextCell)?.textField?.stringValue }
        let completedSpeed = try XCTUnwrap(speed())
        XCTAssertTrue(completedSpeed.hasSuffix("/s")); XCTAssertNotEqual(completedSpeed, "—")
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(speed(), completedSpeed)
        let detailColumn = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "detail" })
        let result = browser.tableView(table, viewFor: detailColumn, row: 0) as? SFTPQueueTextCell
        XCTAssertTrue(result?.textField?.stringValue.contains("server-logs(1).tar.gz") == true)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            browser.window?.appearance = NSAppearance(named: theme)
            for (size, name) in [(NSSize(width: 1180, height: 740), "default"), (NSSize(width: 980, height: 598), "minimum")] {
                browser.window?.setContentSize(size)
                root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                try capture(root, name: "sftp-tasks-\(name)-\(theme == .aqua ? "light" : "dark").png")
            }
        }
    }
    func testFileActionsTrackSelectionReadinessAndMutationAvailability() throws {
        _ = NSApplication.shared
        let pane = SFTPFilePane(remote: false, path: "/test", dragIdentity: UUID())
        pane.show(path: "/test", entries: entries() + [.init(name: "link", attributes: .init(permissions: 0o120777))])
        func button(_ key: String) throws -> ActionButton {
            try XCTUnwrap(descendants(pane).compactMap { $0 as? ActionButton }.first { $0.title == L10n.text(key) })
        }
        let transfer = try button("sftp_file_pane.upload_selected"), rename = try button("sftp_file_pane.rename")
        let delete = try button("common.delete_2"), create = try button("sftp_file_pane.new_folder")
        XCTAssertFalse(transfer.isEnabled); XCTAssertFalse(rename.isEnabled); XCTAssertFalse(delete.isEnabled); XCTAssertTrue(create.isEnabled)
        pane.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertTrue(transfer.isEnabled); XCTAssertTrue(rename.isEnabled); XCTAssertTrue(delete.isEnabled)
        pane.table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        XCTAssertTrue(transfer.isEnabled); XCTAssertFalse(rename.isEnabled)
        pane.transferAvailable = false; XCTAssertFalse(transfer.isEnabled)
        pane.mayMutate = false; XCTAssertFalse(create.isEnabled); XCTAssertFalse(delete.isEnabled)
        pane.busy = true; XCTAssertFalse(pane.directoryButton.isEnabled); XCTAssertFalse(pane.pathField.isEnabled)
    }
    func testQueueActionsFollowSelectedTaskStateAndKeepRetryBehavior() throws {
        _ = NSApplication.shared
        let session = Session(), browser = SFTPBrowserWindowController(session: session)
        defer { browser.window?.close() }
        browser.showOfflinePreview()
        let root = try XCTUnwrap(browser.window?.contentView)
        let table = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTableView }.first { $0.tableColumns.contains { $0.identifier.rawValue == "speed" } })
        func button(_ key: String) throws -> ActionButton {
            try XCTUnwrap(descendants(root).compactMap { $0 as? ActionButton }.first { $0.title == L10n.text(key) })
        }
        let cancel = try button("sftp_browser_window_controller.cancel_selected")
        let retry = try button("sftp_browser_window_controller.retry_selected")
        let clear = try button("sftp_browser_window_controller.clear_finished")
        XCTAssertFalse(cancel.isEnabled); XCTAssertFalse(retry.isEnabled); XCTAssertTrue(clear.isEnabled)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertFalse(cancel.isEnabled); XCTAssertFalse(retry.isEnabled)
        table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        XCTAssertTrue(cancel.isEnabled); XCTAssertFalse(retry.isEnabled)
        cancel.handler?()
        XCTAssertFalse(cancel.isEnabled); XCTAssertTrue(retry.isEnabled)
        retry.handler?(); XCTAssertEqual(browser.numberOfRows(in: table), 5)
        let state = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "state" })
        XCTAssertEqual((browser.tableView(table, viewFor: state, row: 3) as? SFTPStatusCell)?.textField?.stringValue, L10n.text("sftp.job.cancelled"))
        clear.handler?(); XCTAssertEqual(browser.numberOfRows(in: table), 3)
    }
    func testOfflinePreviewCanBrowseSampleFoldersWithoutResolvingAnEndpoint() throws {
        _ = NSApplication.shared
        let session = Session(); session.canOpenSFTP = false
        let browser = SFTPBrowserWindowController(session: session)
        defer { browser.window?.close() }
        browser.showOfflinePreview()
        let root = try XCTUnwrap(browser.window?.contentView)
        let panes = descendants(root).compactMap { $0 as? SFTPFilePane }
        let remote = try XCTUnwrap(panes.first { $0.remote })
        remote.onNavigate?("/srv/another"); XCTAssertEqual(remote.directory, "/srv/another")
        remote.onNavigate?("."); XCTAssertEqual(remote.directory, "/home/demo")
        XCTAssertTrue(remote.directoryButton.isEnabled); XCTAssertNil(browser.endpoint)
        let local = try XCTUnwrap(panes.first { !$0.remote })
        local.onNavigate?("/Users/demo/Downloads")
        XCTAssertEqual(local.directory, "/Users/demo/Downloads"); XCTAssertTrue(local.directoryButton.isEnabled)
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
