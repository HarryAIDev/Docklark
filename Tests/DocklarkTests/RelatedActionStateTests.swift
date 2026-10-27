import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class RelatedActionStateTests: XCTestCase {
    private final class Vault: PasswordVault {
        func password(account: String) async throws -> String? { nil }
        func save(_ password: String, account: String) async throws {}
        func remove(account: String) async throws {}
    }
    private final class FileSession: SFTPBrowserSession {
        let id = UUID()
        var inputGeneration = UUID()
        var canOpenSFTP = true
        let endpointLabel = "audit@example.invalid:22"
        var sftpEndpoint: SFTPEndpoint? { nil }
        var auxiliaryUnavailableReason: String? { "Offline UI fixture" }
    }
    private func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    private func temporaryDirectory() throws -> URL {
        _ = NSApplication.shared
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-related-actions-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func defaults() throws -> UserDefaults {
        let suite = "Docklark.ActionStates." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }; return defaults
    }
    private func choosePage(_ index: Int, in root: NSView) throws {
        let pages = try XCTUnwrap(views(root).compactMap { $0 as? NSSegmentedControl }.first)
        pages.selectedSegment = index
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pages.action), to: pages.target, from: pages))
    }
    private func button(_ title: String, in root: NSView) throws -> NSButton {
        try XCTUnwrap(views(root).compactMap { $0 as? NSButton }.first { $0.title == title })
    }

    func testWorkbenchRefreshesSessionsAndCatalogWithoutResettingSearchOrSelection() throws {
        let directory = try temporaryDirectory(), store = CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: Vault())
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        let settings = WorkbenchSettingsController(catalog: store)
        settings.showWindow(nil); defer { settings.close(); workspace.close() }
        let root = try XCTUnwrap(settings.window?.contentView)
        let picker = try XCTUnwrap(views(root).compactMap { $0 as? NSPopUpButton }.first)
        XCTAssertEqual(picker.numberOfItems, 1)
        let a = ConnectionProfile(name: "Saved A", host: "a.invalid", username: "demo")
        XCTAssertTrue(store.upsert(a)); workspace.open(a, startImmediately: false)
        settings.updateStatus()
        XCTAssertEqual(picker.numberOfItems, 2)
        picker.selectItem(at: 1); XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(picker.action), to: picker.target, from: picker))
        let id = try XCTUnwrap(workspace.selected?.id)
        let b = ConnectionProfile(name: "Saved B", host: "b.invalid", username: "demo")
        workspace.open(b, startImmediately: false); settings.updateStatus()
        XCTAssertEqual(picker.selectedItem?.representedObject as? UUID, id)
        XCTAssertEqual(picker.numberOfItems, 3)
        workspace.closeTab(id); settings.updateStatus()
        XCTAssertEqual(picker.selectedItem?.representedObject as? UUID, id)
        XCTAssertFalse(try XCTUnwrap(picker.selectedItem).isEnabled)
        try choosePage(4, in: root)
        let table = try XCTUnwrap(views(root).compactMap { $0 as? NSTableView }.first)
        let search = try XCTUnwrap(views(root).compactMap { $0 as? NSSearchField }.first)
        search.stringValue = "Saved"; settings.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertTrue(store.upsert(b))
        XCTAssertEqual(table.numberOfRows, 2); XCTAssertEqual(search.stringValue, "Saved")
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertTrue(store.modify { $0.connections.removeAll { $0.id == a.id } })
        XCTAssertEqual(table.numberOfRows, 1); XCTAssertEqual(table.selectedRow, -1)
        XCTAssertFalse(try button(toolText("编辑连接行为…", "Edit connection behavior…"), in: root).isEnabled)
    }

    func testWorkflowButtonsTrackTransferBusyAndRecoveryWithinSameSSHGeneration() async throws {
        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }
        try await fixture.local()
        let port = try fixture.startServer()
        try await Task.sleep(for: .milliseconds(200))
        fixture.type(fixture.connectCommand(port: port)); try await fixture.wait { fixture.session.state == .connected }
        let store = CatalogStore(url: fixture.directory.appendingPathComponent("actions/catalog.json"), passwords: Vault())
        let configuration = WorkbenchStore.forCatalog(store)
        fixture.session.workbench = WorkbenchSessionController(session: fixture.session, store: configuration)
        XCTAssertTrue(configuration.modify { $0.workflows = [TerminalWorkflow(name: "Only pause", steps: [.init(.pause)])] })
        let settings = WorkbenchSettingsController(catalog: store, sessionProvider: { fixture.session })
        settings.showWindow(nil); defer { settings.close() }
        let root = try XCTUnwrap(settings.window?.contentView)
        try choosePage(2, in: root); settings.updateStatus()
        XCTAssertTrue(try button(toolText("运行", "Run"), in: root).isEnabled)
        let generation = fixture.session.inputGeneration
        // A complete zero-file ZMODEM receive handshake changes input availability without reconnecting.
        // The loopback peer consumes the replies and restores its own TTY before returning to the shell.
        let request = ZCodec.header(ZHeader(.rqinit)).map(String.init).joined(separator: ",")
        let finish = ZCodec.header(ZHeader(.fin)).map(String.init).joined(separator: ",")
        let script = "import os,tty,termios,time; old=termios.tcgetattr(0); tty.setraw(0); os.write(1,bytes([\(request)])); time.sleep(2); os.write(1,bytes([\(finish)])); time.sleep(0.3); os.write(1,b'OO'); time.sleep(0.2); termios.tcflush(0,termios.TCIFLUSH); termios.tcsetattr(0,termios.TCSANOW,old)"
        fixture.type("/usr/bin/python3 -c " + SessionBridge.shellQuote(script) + "\r")
        try await fixture.wait { fixture.session.isTransferring }
        XCTAssertEqual(fixture.session.state, .connected); settings.updateStatus()
        XCTAssertFalse(try button(toolText("运行", "Run"), in: root).isEnabled)
        XCTAssertFalse(try button(toolText("单步", "Step"), in: root).isEnabled)
        try await fixture.wait { !fixture.session.isTransferring && fixture.session.canSendCommands }
        XCTAssertEqual(fixture.session.inputGeneration, generation); settings.updateStatus()
        XCTAssertTrue(try button(toolText("运行", "Run"), in: root).isEnabled)
        XCTAssertTrue(try button(toolText("单步", "Step"), in: root).isEnabled)
    }

    func testGlobalFontPickerWorksWithoutSessionAndPreservesOverrides() throws {
        _ = NSApplication.shared
        let defaults = try defaults(), typography = TerminalTypographySettings(defaults: defaults)
        let inherited = DocklarkTerminalView(frame: .zero), overridden = DocklarkTerminalView(frame: .zero)
        typography.register(inherited); typography.register(overridden)
        let override = try XCTUnwrap(NSFont(name: "Menlo", size: 21)); overridden.font = override
        let theme = ThemeCenterController(colors: TerminalColorSettings(defaults: defaults), typography: typography, sessionProvider: { nil })
        let font = try button(toolText("字体…", "Font…"), in: theme.view)
        XCTAssertFalse(font.isEnabled)
        let scope = try XCTUnwrap(views(theme.view).compactMap { $0 as? NSPopUpButton }.first {
            $0.itemTitles.contains(toolText("字体：全局默认", "Font: Global default"))
        })
        scope.selectItem(at: 1); XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(scope.action), to: scope.target, from: scope))
        XCTAssertTrue(font.isEnabled)
        let manager = NSFontManager.shared, oldTarget = manager.target, oldAction = manager.action
        defer { manager.fontPanel(false)?.close(); manager.target = oldTarget; manager.action = oldAction }
        font.performClick(nil); XCTAssertTrue(manager.fontPanel(false)?.isVisible == true)
        let selected = try XCTUnwrap(NSFont(name: "Menlo", size: 17))
        XCTAssertTrue(theme.applyFont(selected))
        XCTAssertEqual(TerminalTypographySettings(defaults: defaults).font, selected)
        XCTAssertEqual(inherited.font, selected); XCTAssertEqual(overridden.font, override)
        scope.selectItem(at: 0); theme.updateFontControls()
        XCTAssertFalse(font.isEnabled); XCTAssertFalse(theme.applyFont(override))
    }

    func testKeyActionsFollowSelectionImportFailureAndDeletion() throws {
        let directory = try temporaryDirectory(), library = SSHKeyLibrary(directory: directory.appendingPathComponent("keys"))
        let manager = SSHKeyManagerController(library: library); defer { manager.close() }
        manager.messagePresenter = { _, _ in }; manager.confirmDeletion = { _ in true }
        let root = try XCTUnwrap(manager.window?.contentView)
        let titles = ["ssh_key_manager_controller.properties_public_key", "ssh_key_manager_controller.copy_public_key", "common.export", "common.delete_2"].map { L10n.text($0) }
        for title in titles { XCTAssertFalse(try button(title, in: root).isEnabled) }
        let use = try button(L10n.text("ssh_key_manager_controller.use_selected_private_key"), in: root)
        XCTAssertFalse(use.isEnabled)
        let key = try library.generate(name: "Isolated key", algorithm: .ed25519, comment: "test", passphrase: "")
        manager.finishKeyOperation(.success(key))
        for title in titles { XCTAssertTrue(try button(title, in: root).isEnabled) }
        XCTAssertTrue(use.isEnabled)
        let publicFile = directory.appendingPathComponent("public-only.pub")
        try Data(library.publicKey(key).utf8).write(to: publicFile)
        let publicKey = try library.importKey(from: publicFile, name: "Public only", privateKey: false)
        manager.finishKeyOperation(.success(publicKey))
        XCTAssertFalse(use.isEnabled)
        for title in titles { XCTAssertTrue(try button(title, in: root).isEnabled) }
        let table = try XCTUnwrap(views(root).compactMap { $0 as? NSTableView }.first)
        table.deselectAll(nil)
        manager.finishKeyOperation(.failure(ConfigurationError("Expected import failure")))
        for title in titles { XCTAssertFalse(try button(title, in: root).isEnabled) }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try button(L10n.text("common.delete_2"), in: root).performClick(nil)
        XCTAssertEqual(table.selectedRow, -1)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try button(L10n.text("common.delete_2"), in: root).performClick(nil)
        XCTAssertEqual(table.numberOfRows, 0)
        for title in titles { XCTAssertFalse(try button(title, in: root).isEnabled) }
        XCTAssertFalse(use.isEnabled)
        XCTAssertTrue(try button(L10n.text("ssh_key_manager_controller.generate"), in: root).isEnabled)
    }

    func testFilePanelInvalidationUpdatesOuterControlsAndNeverReusesNewGeneration() async throws {
        _ = NSApplication.shared
        let session = FileSession()
        let files = SFTPBrowserWindowController(session: session, defaults: try defaults())
        defer { files.close() }
        files.present()
        let root = try XCTUnwrap(files.window?.contentView)
        let destination = try XCTUnwrap(views(root).compactMap { $0 as? NSButton }.first {
            $0.accessibilityLabel() == toolText("下载目标目录，可点击更换", "Download folder; click to change")
        })
        for _ in 0..<100 where !destination.isEnabled { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(destination.isEnabled)
        session.inputGeneration = UUID()
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertFalse(files.isAvailable); XCTAssertFalse(files.localPane.available)
        XCTAssertFalse(destination.isEnabled); XCTAssertFalse(files.concurrencyButton.isEnabled)
        XCTAssertFalse(try button(toolText("上传…", "Upload…"), in: root).isEnabled)
        let fresh = SFTPBrowserWindowController(session: session, defaults: try defaults()); defer { fresh.close() }
        XCTAssertTrue(fresh.isAvailable); XCTAssertFalse(files.isAvailable)
    }
}
