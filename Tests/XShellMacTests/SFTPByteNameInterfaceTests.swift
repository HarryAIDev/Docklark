import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SFTPByteNameInterfaceTests: XCTestCase {
    private let byteName = SFTPName(rawBytes: Data([0x41, 0xC5, 0xA4, 0xB3, 0x31, 0x7D]))
    private func defaults() throws -> UserDefaults {
        let suite = "Docklark.ByteNames." + UUID().uuidString
        let value = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { value.removePersistentDomain(forName: suite) }; return value
    }
    private func invoke(_ title: String, menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.items.first { $0.title == title })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
    func testLegacyFavoritesMigrateAndRawPathsSurviveReload() throws {
        let defaults = try defaults(), legacy = Data(#"[{"scope":{"local":{}},"value":{"favorites":["/Users/demo/中文"],"recent":["/tmp"]}}]"#.utf8)
        defaults.set(legacy, forKey: SFTPDirectoryShortcutsStore.legacyPreferenceKey)
        let store = SFTPDirectoryShortcutsStore(defaults: defaults)
        XCTAssertEqual(store.shortcuts(for: .local).favorites, ["/Users/demo/中文"])
        XCTAssertNotNil(defaults.data(forKey: SFTPDirectoryShortcutsStore.preferenceKey))
        XCTAssertEqual(defaults.data(forKey: SFTPDirectoryShortcutsStore.legacyPreferenceKey), legacy)
        let scope = SFTPDirectoryScope.remote(host: "test.invalid", port: 22, username: "ops")
        let path = try SFTPRemotePath("/root").appending(byteName)
        store.recordVisit(path, in: scope); store.setFavorite(path, in: scope, saved: true)
        let next = SFTPDirectoryShortcutsStore(defaults: defaults)
        XCTAssertEqual(next.shortcuts(for: scope).recent, [path]); XCTAssertEqual(next.shortcuts(for: scope).favorites, [path])
        XCTAssertTrue(next.shortcuts(for: .remote(host: "test.invalid", port: 23, username: "ops")).favorites.isEmpty)
        next.recordVisit(path, in: .local)
        XCTAssertEqual(next.shortcuts(for: .local).recent, ["/tmp"])
    }
    func testNavigationRefreshAndActionsUseRawNames() throws {
        _ = NSApplication.shared
        let pane = SFTPFilePane(remote: true, path: "/root", dragIdentity: UUID())
        let entry = SFTPEntry(rawName: byteName, attributes: .init(permissions: 0o40700))
        let path = try SFTPRemotePath("/root").appending(byteName)
        pane.show(path: "/root", entries: [entry])
        var navigated: SFTPRemotePath?, renamed: SFTPName?, deleted: SFTPName?
        pane.onNavigatePath = { navigated = $0 }; pane.onRename = { renamed = $0.rawName }; pane.onDelete = { deleted = $0.first?.rawName }
        try invoke(L10n.text("sftp_file_pane.open_folder"), menu: pane.makeContextMenu(row: 0))
        XCTAssertEqual(navigated, path)
        try invoke(L10n.text("sftp_file_pane.rename"), menu: pane.makeContextMenu(row: 0))
        try invoke(L10n.text("common.delete_2"), menu: pane.makeContextMenu(row: 0))
        XCTAssertEqual(renamed, byteName); XCTAssertEqual(deleted, byteName)
        pane.show(path: path, entries: [entry]); XCTAssertEqual(pane.submittedPath(), path)
        try invoke(L10n.text("sftp_file_pane.refresh"), menu: pane.makeContextMenu(row: 0))
        XCTAssertEqual(navigated, path)
        pane.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pane.pathField))
        XCTAssertEqual(pane.submittedPath().rawBytes, Data(path.display.utf8))
        pane.pathField.stringValue = "/root/literal\\xFF"
        XCTAssertEqual(pane.submittedPath().rawBytes, Data("/root/literal\\xFF".utf8))
        let menu = pane.makeContextMenu(row: 0); pane.isSessionCurrent = { false }; deleted = nil
        try invoke(L10n.text("common.delete_2"), menu: menu); XCTAssertNil(deleted)
    }
    func testPasteAndDragRetainBytesAndRejectMismatchedWindow() throws {
        _ = NSApplication.shared
        let pane = SFTPFilePane(remote: true, path: "/root", dragIdentity: UUID())
        pane.show(path: "/root", entries: [.init(rawName: byteName, attributes: .init(permissions: 0o100600))])
        let path = try SFTPRemotePath("/root").appending(byteName)
        let pasteboard = NSPasteboard.withUniqueName(); defer { pasteboard.releaseGlobally() }
        SFTPPathPasteboard.write([path], to: pasteboard, remote: true)
        XCTAssertEqual(SFTPPathPasteboard.singlePath(from: pasteboard), path)
        let editor = SFTPPathFieldEditor(); editor.pathField = pane.pathField; editor.pathPasteboard = pasteboard
        editor.paste(nil); XCTAssertEqual(pane.submittedPath(), path)
        pane.pathField.stringValue += "-edited"
        XCTAssertNotEqual(pane.submittedPath(), path)
        let item = try XCTUnwrap(pane.tableView(pane.table, pasteboardWriterForRow: 0) as? NSPasteboardItem)
        XCTAssertEqual(pane.remotePaths([item]), [path])
        let other = SFTPFilePane(remote: false, path: "/tmp", dragIdentity: UUID())
        XCTAssertTrue(other.remotePaths([item]).isEmpty)
        pasteboard.setString("different", forType: .string)
        XCTAssertNil(SFTPPathPasteboard.singlePath(from: pasteboard))
        SFTPPathPasteboard.write([path], to: pasteboard, remote: false)
        XCTAssertNil(pasteboard.data(forType: SFTPPathPasteboard.type))
    }
    private final class Session: SFTPBrowserSession {
        let id = UUID(), inputGeneration = UUID()
        let canOpenSFTP = true
        let endpointLabel = "preview@test.invalid:22"
        let sftpEndpoint: SFTPEndpoint? = nil
        let auxiliaryUnavailableReason: String? = nil
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func testByteNamesRenderInExistingLayoutAndFieldEditor() async throws {
        _ = NSApplication.shared
        let session = Session(), browser = SFTPBrowserWindowController(session: session, defaults: try defaults())
        defer { browser.window?.close() }
        browser.showOfflinePreview()
        let window = try XCTUnwrap(browser.window), root = try XCTUnwrap(window.contentView)
        let pane = try XCTUnwrap(descendants(root).compactMap { $0 as? SFTPFilePane }.first { $0.remote })
        let path = try SFTPRemotePath("/root").appending(byteName)
        pane.show(path: path, entries: [.init(rawName: byteName, attributes: .init(size: 123, permissions: 0o100600)),
            .init(name: "中文正常文件.txt", attributes: .init(size: 456, permissions: 0o100600))])
        XCTAssertTrue(browser.windowWillReturnFieldEditor(window, to: pane.pathField) is SFTPPathFieldEditor)
        window.setContentSize(NSSize(width: 1180, height: 740)); window.makeKeyAndOrderFront(nil)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance); root.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100)); root.displayIfNeeded()
            XCTAssertFalse(root.hasAmbiguousLayout)
            XCTAssertEqual(pane.location, path)
            if let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory + "/sftp-byte-names-" + (appearance == .aqua ? "light" : "dark") + ".png"]
                try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
            }
        }
    }
}
