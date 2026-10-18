import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SFTPDirectoryShortcutsTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let name = "Docklark.DirectoryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }
    private func invoke(_ item: NSMenuItem) throws {
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
    private func item(_ title: String, in menu: NSMenu) throws -> NSMenuItem {
        try XCTUnwrap(menu.items.first { $0.title == title })
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testFavoritesPersistInOrderAndWindowsReadLatestEdits() throws {
        let defaults = try defaults(), first = SFTPDirectoryShortcutsStore(defaults: defaults)
        let second = SFTPDirectoryShortcutsStore(defaults: defaults)
        first.setFavorite("/Users/demo/中文 项目", in: .local, saved: true)
        second.setFavorite("/Volumes/Backup", in: .local, saved: true)
        first.setFavorite("/Users/demo/中文 项目", in: .local, saved: true)
        XCTAssertEqual(second.shortcuts(for: .local).favorites, ["/Users/demo/中文 项目", "/Volumes/Backup"])
        second.setFavorite("/Users/demo/中文 项目", in: .local, saved: false)
        XCTAssertEqual(SFTPDirectoryShortcutsStore(defaults: defaults).shortcuts(for: .local).favorites, ["/Volumes/Backup"])
    }
    func testRecentFoldersAreDeduplicatedBoundedAndClearIndependently() {
        let store = SFTPDirectoryShortcutsStore(persists: false)
        store.setFavorite("/saved", in: .local, saved: true)
        for i in 0..<12 { store.recordVisit("/folder/\(i)", in: .local) }
        store.recordVisit("/folder/5", in: .local)
        let recent = store.shortcuts(for: .local).recent
        XCTAssertEqual(recent.count, 10); XCTAssertEqual(recent.first, "/folder/5")
        XCTAssertEqual(Set(recent).count, 10); XCTAssertFalse(recent.contains("/folder/1"))
        store.clearRecent(in: .local)
        XCTAssertTrue(store.shortcuts(for: .local).recent.isEmpty)
        XCTAssertEqual(store.shortcuts(for: .local).favorites, ["/saved"])
    }
    func testRemoteScopeSurvivesReconnectAndSeparatesHostPortAndAccount() throws {
        let store = SFTPDirectoryShortcutsStore(defaults: try defaults())
        func scope(_ socket: String, host: String = "example.test", port: Int = 22, user: String = "ops") throws -> SFTPDirectoryScope {
            SFTPDirectoryScope(endpoint: try SFTPEndpoint(generation: UUID(), socketPath: socket, host: host, port: port, username: user))
        }
        let original = try scope("/tmp/docklark-test/m-one"), reconnected = try scope("/tmp/docklark-test/m-two")
        store.setFavorite("/srv/releases", in: original, saved: true); store.recordVisit("/var/log", in: original)
        XCTAssertEqual(store.shortcuts(for: reconnected).favorites, ["/srv/releases"])
        XCTAssertEqual(store.shortcuts(for: reconnected).recent, ["/var/log"])
        for other in [SFTPDirectoryScope.local, try scope("/tmp/docklark-test/m-three", host: "other.test"),
                      try scope("/tmp/docklark-test/m-four", port: 2222), try scope("/tmp/docklark-test/m-five", user: "root")] {
            XCTAssertEqual(store.shortcuts(for: other), SFTPDirectoryShortcuts())
        }
    }
    func testMalformedPreferencesAndUnresolvedPathsDoNotBreakMenuStorage() throws {
        let defaults = try defaults(); defaults.set(Data("broken".utf8), forKey: SFTPDirectoryShortcutsStore.preferenceKey)
        let store = SFTPDirectoryShortcutsStore(defaults: defaults)
        for path in ["", ".", "relative", "/bad\0path"] {
            store.recordVisit(path, in: .local); store.setFavorite(path, in: .local, saved: true)
        }
        XCTAssertEqual(store.shortcuts(for: .local), SFTPDirectoryShortcuts())
        store.recordVisit("/valid", in: .local)
        XCTAssertEqual(store.shortcuts(for: .local).recent, ["/valid"])
    }
    func testLocalMenuGroupsLocationsMarksCurrentAndSupportsLiteralPaths() throws {
        _ = NSApplication.shared
        let store = SFTPDirectoryShortcutsStore(persists: false)
        let pane = SFTPFilePane(remote: false, path: "/home", dragIdentity: UUID(), shortcutsStore: store)
        let path = "/Volumes/中文 ' $HOME [backup]"
        pane.localLocations = { [.init(title: "Test Home", path: "/home", icon: .home)] }
        pane.show(path: "/home", entries: [])
        store.setFavorite(path, in: .local, saved: true)
        var visited: [String] = []; pane.onNavigate = { visited.append($0) }
        let menu = pane.makeDirectoryMenu()
        for key in ["favorites", "recent"] {
            XCTAssertFalse(try item(L10n.text("sftp.locations." + key), in: menu).isEnabled)
        }
        XCTAssertEqual(try item("Test Home", in: menu).state, .on)
        let favorite = try item(path, in: menu)
        XCTAssertNotNil(favorite.image); XCTAssertEqual(favorite.toolTip, path)
        XCTAssertEqual(favorite.preferredImageVisibility, .visible)
        try invoke(favorite); XCTAssertEqual(visited, [path])
        try invoke(try item(L10n.text("sftp.locations.favorite"), in: menu))
        XCTAssertEqual(store.shortcuts(for: .local).favorites, [SFTPRemotePath(path), "/home"])
        let remove = try XCTUnwrap(try item(L10n.text("sftp.locations.remove_favorite"), in: pane.makeDirectoryMenu()).submenu)
        try invoke(try item(path, in: remove))
        XCTAssertEqual(store.shortcuts(for: .local).favorites, ["/home"])
    }
    func testFinderStyleLocationsStartWithComputerAndDiskAndUseColorIcons() throws {
        _ = NSApplication.shared
        let locations = SFTPDirectoryLocation.localLocations()
        XCTAssertEqual(locations.first?.title, L10n.text("sftp.locations.computer"))
        XCTAssertEqual(locations.first?.path, "/Volumes")
        XCTAssertEqual(locations.dropFirst().first?.path, "/")
        XCTAssertTrue(locations.contains { $0.path == NSHomeDirectory() })
        let original = try XCTUnwrap(NSImage(named: NSImage.computerName))
        let size = original.size
        for icon in [SFTPDirectoryLocation.Icon.computer, .volume, .folder, .standardFolder(.desktopDirectory)] {
            let image = SFTPDirectoryLocation.image(for: icon)
            XCTAssertEqual(image.size, NSSize(width: 16, height: 16))
            XCTAssertFalse(image.isTemplate)
        }
        XCTAssertEqual(original.size, size)
    }
    func testRemoteHomeUsesServerResolvedPathAndNeverInventsUnixFolders() throws {
        _ = NSApplication.shared
        let pane = SFTPFilePane(remote: true, path: ".", dragIdentity: UUID())
        pane.directoryScope = .remote(host: "gateway.test", port: 22, username: "ops")
        pane.show(path: "/virtual/home", entries: [], isHome: true)
        let menu = pane.makeDirectoryMenu(), home = try item(L10n.text("sftp_file_pane.home"), in: menu)
        XCTAssertEqual(home.state, .on)
        var path: String?; pane.onNavigate = { path = $0 }; try invoke(home); XCTAssertEqual(path, ".")
        XCTAssertEqual(pane.shortcutsStore.shortcuts(for: try XCTUnwrap(pane.directoryScope)).recent, ["/virtual/home"])
        XCTAssertFalse(menu.items.contains { ($0.representedObject as? String) == "/home/ops" })
    }
    func testRefreshAndFailurePreserveHistoryAndSuccessfulDirectory() throws {
        _ = NSApplication.shared
        let store = SFTPDirectoryShortcutsStore(persists: false)
        let pane = SFTPFilePane(remote: false, path: "/first", dragIdentity: UUID(), shortcutsStore: store)
        pane.show(path: "/first", entries: [])
        // A second window visits another folder; refreshing this one must not steal recency.
        store.recordVisit("/second", in: .local)
        pane.show(path: "/first", entries: [])
        XCTAssertEqual(store.shortcuts(for: .local).recent, ["/second", "/first"])
        store.setFavorite("/missing", in: .local, saved: true)
        pane.pathField.stringValue = "/missing"; pane.busy = true; pane.showError("Missing folder")
        XCTAssertEqual(pane.directory, "/first"); XCTAssertEqual(pane.pathField.stringValue, "/first")
        XCTAssertEqual(store.shortcuts(for: .local).recent, ["/second", "/first"])
        XCTAssertEqual(store.shortcuts(for: .local).favorites, ["/missing"])
    }
    func testMenuActionsRecheckBusyDirectoryAndSessionValidity() throws {
        _ = NSApplication.shared
        let pane = SFTPFilePane(remote: false, path: "/first", dragIdentity: UUID())
        pane.localLocations = { [.init(title: "Root", path: "/", icon: .volume)] }
        pane.show(path: "/first", entries: [])
        var visits = 0; pane.onNavigate = { _ in visits += 1 }
        let menu = pane.makeDirectoryMenu(), root = try item("Root", in: menu)
        let favorite = try item(L10n.text("sftp.locations.favorite"), in: menu)
        pane.busy = true; try invoke(root); try invoke(favorite)
        pane.busy = false; pane.show(path: "/second", entries: []); try invoke(root); try invoke(favorite)
        let fresh = pane.makeDirectoryMenu()
        pane.isSessionCurrent = { false }
        try invoke(try item("Root", in: fresh)); try invoke(try item(L10n.text("sftp.locations.favorite"), in: fresh))
        XCTAssertEqual(visits, 0); XCTAssertTrue(pane.shortcutsStore.shortcuts(for: .local).favorites.isEmpty)
    }
    private final class Session: SFTPBrowserSession {
        let id = UUID()
        var inputGeneration = UUID()
        let canOpenSFTP = true
        let endpointLabel = "demo@example.test:22"
        let sftpEndpoint: SFTPEndpoint? = nil
        let auxiliaryUnavailableReason: String? = "Offline test"
    }
    func testControllerRecordsOnlySuccessfulLocalListingAndRejectsReconnectedMenu() async throws {
        _ = NSApplication.shared
        let defaults = try defaults(), session = Session()
        let browser = SFTPBrowserWindowController(session: session, defaults: defaults)
        defer { browser.window?.close() }
        let pane = try XCTUnwrap(descendants(try XCTUnwrap(browser.window?.contentView)).compactMap { $0 as? SFTPFilePane }.first { !$0.remote })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-中文 空格-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func settle() async throws {
            for _ in 0..<200 {
                if !pane.busy { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Local directory listing did not finish")
        }
        pane.onNavigate?(directory.path); try await settle()
        XCTAssertEqual(pane.directory, directory.path)
        pane.onNavigate?(directory.appendingPathComponent("missing").path); try await settle()
        XCTAssertEqual(pane.directory, directory.path)
        XCTAssertEqual(SFTPDirectoryShortcutsStore(defaults: defaults).shortcuts(for: .local).recent, [SFTPRemotePath(directory.path)])
        let menu = pane.makeDirectoryMenu(); session.inputGeneration = UUID()
        try invoke(try item(L10n.text("sftp.locations.favorite"), in: menu))
        XCTAssertTrue(SFTPDirectoryShortcutsStore(defaults: defaults).shortcuts(for: .local).favorites.isEmpty)
    }
}
