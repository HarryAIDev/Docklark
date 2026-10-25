import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import XShellMac

@MainActor
private final class SnippetTestVault: PasswordVault {
    var values: [String: String] = [:]
    func password(account: String) async throws -> String? { values[account] }
    func save(_ password: String, account: String) async throws { values[account] = password }
    func remove(account: String) async throws { values.removeValue(forKey: account) }
}

@MainActor
final class WorkbenchFeatureUITests: XCTestCase {
    private func store(vault: (any PasswordVault)? = nil) throws -> CatalogStore {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-workbench-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: vault ?? SnippetTestVault())
    }
    private func workspace(_ store: CatalogStore) -> SessionWindowController {
        let window = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false))
        window.showWindow(nil); addTeardownBlock { @MainActor in window.window?.close() }; return window
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func capture(_ window: NSWindow?, _ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
    func testPersistentRulesStayIndependentOfFindAndDoNotChangeCopiedText() async throws {
        let terminal = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        terminal.feed(text: "ERROR 中文\r\nWARN second\r\n")
        let before = terminal.getBufferAsData(), id = UUID()
        let rule = TerminalHighlightRule(id: id, pattern: "ERROR", options: SearchOptions(), foreground: 0xFF4444, background: nil)
        await terminal.refreshPersistentHighlights([rule])
        XCTAssertEqual(terminal.persistentHighlightSummary[id], 1)
        let snapshot = terminal.searchSnapshot("WARN")
        XCTAssertTrue(terminal.setSearchHighlights(snapshot, current: 0, palette: .init(matchBackground: 0xFFFF00, currentBackground: 0x00FFFF, matchForeground: 0, currentForeground: 0)))
        XCTAssertEqual(terminal.searchHighlightSummary.total, 1)
        terminal.clearSearchHighlights(); XCTAssertEqual(terminal.persistentHighlightSummary[id], 1)
        terminal.feed(text: "ERROR third\r\n"); await terminal.refreshPersistentHighlights([rule])
        XCTAssertEqual(terminal.persistentHighlightSummary[id], 2)
        XCTAssertTrue(terminal.getBufferAsData().starts(with: before.prefix(10)))
        terminal.selectAll(); XCTAssertFalse((terminal.getSelection() ?? "").contains("\u{1b}"))
        await terminal.refreshPersistentHighlights([]); XCTAssertTrue(terminal.persistentHighlightSummary.isEmpty)
    }
    func testSnapshotRestoresSplitTabsAsPendingHomesWithNoProcesses() async throws {
        let store = try store(), source = workspace(store)
        let profile = ConnectionProfile(name: "Production", host: "example.invalid", username: "operator")
        XCTAssertTrue(store.upsert(profile))
        source.open(profile, startImmediately: false)
        source.open(profile, startImmediately: false, at: 0)
        source.window?.setContentSize(NSSize(width: 1400, height: 900)); source.window?.contentView?.layoutSubtreeIfNeeded()
        let id = try XCTUnwrap(source.selected?.id)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(id, from: source, to: source, pane: source.layout.activePane, edge: .right))
        source.setTabColor(0x123456, for: id); source.toggleTabLock(id)
        let snapshot = source.snapshot(); try snapshot.validate()
        let restored = workspace(store); try restored.restore(snapshot)
        XCTAssertEqual(restored.layout.panes.count, 2); XCTAssertEqual(restored.layout.tabs.count, 2)
        XCTAssertTrue(restored.sessions.isEmpty); XCTAssertFalse(restored.hasRunningSession)
        let homes = restored.layout.tabs.compactMap { restored.tab($0)?.home }
        XCTAssertEqual(homes.count, 2); XCTAssertTrue(homes.allSatisfy { $0.restoredProfileID == profile.id })
        XCTAssertTrue(homes.contains { $0.isLocked && $0.tabAppearance.colorOverride == 0x123456 })
        XCTAssertTrue(store.modify { $0.connections.removeAll() })
        let missing = workspace(store); try missing.restore(snapshot); XCTAssertFalse(missing.hasRunningSession)
    }
    func testRestoredTabTitlesAndAccessibilitySurviveEmptyLegacyNamesAndRepeatedRoundTrips() throws {
        let store = try store(), source = workspace(store)
        let profile = ConnectionProfile(name: "Saved host", host: "example.invalid", username: "operator")
        XCTAssertTrue(store.upsert(profile)); source.open(profile, startImmediately: false)
        source.addHomeTab()
        let emptyID = try XCTUnwrap(source.selectedTabID)
        source.addHomeTab()
        let customName = "  我的笔记 / Notes  "
        try XCTUnwrap(source.tab(try XCTUnwrap(source.selectedTabID))?.home).restoredName = customName
        let original = source.snapshot()
        for legacyName in ["", " \n "] {
            var snapshot = original
            snapshot.tabs[try XCTUnwrap(snapshot.tabs.firstIndex { $0.id == emptyID })].name = legacyName
            for _ in 0..<2 {
                let encoded = try JSONEncoder().encode(snapshot)
                let target = workspace(store)
                try target.restore(JSONDecoder().decode(WorkspaceWindowSnapshot.self, from: encoded))
                XCTAssertFalse(target.hasRunningSession); XCTAssertTrue(target.sessions.isEmpty)
                let tabs = descendants(try XCTUnwrap(target.window?.contentView)).compactMap { $0 as? SessionTabButton }
                XCTAssertEqual(tabs.count, 3)
                for tab in tabs {
                    let home = try XCTUnwrap(target.tab(tab.sessionID)?.home)
                    let expected = home.restoredProfileID != nil ? profile.name : home.restoredName == customName ? customName : L10n.text("common.new_tab")
                    XCTAssertTrue(tab.attributedTitle.string.hasSuffix(expected), tab.attributedTitle.string)
                    XCTAssertEqual(tab.closeButton.accessibilityLabel(), L10n.text("session_tab_button.close", expected))
                    XCTAssertTrue(tab.toolTip?.hasPrefix(expected + "\n") == true)
                    let toggle = try XCTUnwrap(tab.subviews.compactMap { $0 as? NSButton }.first { $0 !== tab.closeButton })
                    XCTAssertTrue(toggle.accessibilityLabel()?.hasSuffix(expected) == true)
                    XCTAssertEqual(toggle.accessibilityHelp(), tab.toolTip)
                    if home.restoredProfileID != nil { XCTAssertTrue(tab.toolTip?.contains("operator @ example.invalid : 22") == true) }
                }
                snapshot = target.snapshot()
            }
        }
    }
    func testSensitiveSnippetMigrationStoresOnlyReferenceAndRollsBackOnCatalogFailure() async throws {
        let vault = SnippetTestVault(), store = try store(vault: vault), command = QuickCommand(name: "Token", text: "temporary-example")
        XCTAssertTrue(store.upsert(command)); var errors = 0; store.reportError = { _, _ in errors += 1 }
        await store.saveSensitiveSnippet(command, value: command.text, expected: command)
        let converted = try XCTUnwrap(store.value.commands.first), id = try XCTUnwrap(converted.secretReference)
        XCTAssertEqual(vault.values[SensitiveSnippet.account(id)], command.text)
        XCTAssertTrue(converted.text.isEmpty); XCTAssertEqual(converted.mode, .send)
        XCTAssertFalse(try String(contentsOf: store.file.url, encoding: .utf8).contains(command.text))
        let backup = store.file.url.appendingPathExtension("before")
        try FileManager.default.moveItem(at: store.file.url, to: backup)
        try FileManager.default.createDirectory(at: store.file.url, withIntermediateDirectories: false)
        await store.saveSensitiveSnippet(converted, value: "replacement", expected: converted)
        XCTAssertEqual(errors, 1); XCTAssertEqual(vault.values.count, 1); XCTAssertEqual(store.value.commands.first, converted)
    }
    func testNativeCommandEditorAndSettingsPagesFitBothLanguagesAndThemes() async throws {
        let store = try store(), window = workspace(store)
        for language in [L10n.language] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let editor = QuickCommandEditorController(store: store, existing: QuickCommand(name: "Deployment / 部署", text: "printf 'ready\\n'\npwd"))
                let form = editor.prepareNativeEditor(); form.window?.appearance = NSAppearance(named: appearance); form.showWindow(nil)
                let root = try XCTUnwrap(form.window?.contentView); root.layoutSubtreeIfNeeded()
                XCTAssertTrue(form.window?.styleMask.contains(.resizable) == true)
                XCTAssertGreaterThan(editor.commandText.enclosingScrollView?.bounds.height ?? 0, 140)
                XCTAssertGreaterThan(editor.nameField.bounds.width, 250)
                try capture(form.window, "command-\(language.rawValue)-\(appearance.rawValue)"); form.window?.close()
                let settings = WorkbenchSettingsController(catalog: store); settings.window?.appearance = NSAppearance(named: appearance)
                settings.showWindow(nil); let settingsRoot = try XCTUnwrap(settings.window?.contentView)
                settingsRoot.layoutSubtreeIfNeeded()
                let pages = try XCTUnwrap(descendants(settingsRoot).compactMap { $0 as? NSSegmentedControl }.first)
                for index in 0..<pages.segmentCount {
                    pages.selectedSegment = index
                    if let action = pages.action { _ = NSApp.sendAction(action, to: pages.target, from: pages) }
                    settingsRoot.layoutSubtreeIfNeeded()
                    XCTAssertGreaterThan(settingsRoot.bounds.width, 700)
                }
                try capture(settings.window, "settings-\(language.rawValue)-\(appearance.rawValue)"); settings.close()
            }
        }
        try capture(window.window, "home")
    }
    func testConnectionListFitsDefaultWidthAndSensitiveTextIsHidden() throws {
        let store = try store()
        XCTAssertTrue(store.upsert(ConnectionProfile(name: "Long connection / 生产服务器", host: "server.example.invalid", username: "operator")))
        let manager = CatalogManagerController(kind: .connections, store: store); defer { manager.close() }
        manager.window?.setContentSize(NSSize(width: 1024, height: 600)); manager.showWindow(nil)
        let root = try XCTUnwrap(manager.window?.contentView); root.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        XCTAssertEqual(table.tableColumns.filter { !$0.isHidden }.map(\.identifier.rawValue), ["name", "host", "group", "status"])
        XCTAssertLessThanOrEqual(table.tableColumns.filter { !$0.isHidden }.reduce(0) { $0 + $1.width }, table.enclosingScrollView!.contentSize.width + 2)
        try capture(manager.window, "connections")
    }
    func testSnapshotStoreRejectsCorruptFileWithoutOverwritingIt() throws {
        let store = try store(), path = store.file.url.deletingLastPathComponent().appendingPathComponent("workspaces.json")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("corrupt".utf8); try original.write(to: path)
        let snapshots = WorkspaceSnapshotStore(directory: path.deletingLastPathComponent())
        XCTAssertNotNil(snapshots.error); XCTAssertFalse(snapshots.save(WorkspaceSnapshot(name: "x", windows: []), named: false))
        XCTAssertEqual(try Data(contentsOf: path), original)
    }
    func testAuxiliaryTerminalNeverReauthenticatesItsSourceJumpRoute() throws {
        _ = NSApplication.shared
        let source = try SSHSession(profile: ConnectionProfile(name: "source", host: "source.example", username: "demo"))
        var profile = ConnectionProfile(name: "container", host: "source.example", username: "demo")
        profile.workbench = ConnectionWorkbenchSettings(); profile.workbench?.jumpHosts = [UUID()]
        let auxiliary = try SSHSession(profile: profile)
        defer { source.close(); auxiliary.close() }
        let channel = try SSHConnectionChannel(directory: URL(fileURLWithPath: SSHControlPath.sessionDirectoryPath()), generation: source.inputGeneration, host: "source.example", port: 22, username: "demo")
        auxiliary.configureAuxiliary(source: source, target: channel.target, command: "printf ready")
        auxiliary.start()
        XCTAssertEqual(auxiliary.statusText, toolText("原 SSH 会话已结束或重连", "Source SSH session ended or reconnected"))
        XCTAssertFalse(auxiliary.isRunning)
    }
    func testUnsupportedConfigurationDoesNotPublishPartiallyDecodedSettings() throws {
        let store = try store(), directory = store.file.url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = WorkbenchConfiguration(); configuration.version = 99
        configuration.alerts = [TerminalTextRule(name: "unsupported", pattern: "ERROR")]
        try JSONEncoder().encode(configuration).write(to: directory.appendingPathComponent("workbench.json"))
        let loaded = WorkbenchStore(directory: directory)
        XCTAssertNotNil(loaded.error); XCTAssertTrue(loaded.value.alerts.isEmpty)
        let snapshot = WorkspaceSnapshot(name: "unsupported", windows: [])
        let contents = WorkspaceSnapshotStore.Contents(version: 99, last: snapshot, saved: [])
        try JSONEncoder().encode(contents).write(to: directory.appendingPathComponent("workspaces.json"))
        let snapshots = WorkspaceSnapshotStore(directory: directory)
        XCTAssertNotNil(snapshots.error); XCTAssertNil(snapshots.contents.last)
    }
}
