import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
private final class FavoriteTestPasswords: PasswordVault {
    var values: [String: String] = [:]
    var reads = 0
    var writes = 0
    var removed: [String] = []
    func password(account: String) throws -> String? { reads += 1; return values[account] }
    func save(_ password: String, account: String) throws { writes += 1; values[account] = password }
    func remove(account: String) throws { removed.append(account); values.removeValue(forKey: account) }
}

@MainActor
final class FavoriteConnectionMenuTests: XCTestCase {
    private func fixture() throws -> (CatalogStore, FavoriteTestPasswords, SessionWindowController) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FavoriteMenu-" + UUID().uuidString)
        let passwords = FavoriteTestPasswords(), store = CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: passwords)
        store.reportError = { title, detail in XCTFail("\(title): \(detail)") }
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (store, passwords, try workspace(store))
    }
    private func workspace(_ store: CatalogStore) throws -> SessionWindowController {
        let name = "Docklark.FavoriteMenu." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            colors: TerminalColorSettings(defaults: defaults), opacity: WindowOpacitySettings(defaults: defaults),
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        workspace.showWindow(nil); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in
            workspace.window?.close(); defaults.removePersistentDomain(forName: name)
        }
        return workspace
    }
    private func profile(_ name: String = "同名服务器", host: String = "a.example.test", password: Bool = false) -> ConnectionProfile {
        ConnectionProfile(name: name, host: host, username: "tester", group: "正式/数据库", favorite: true,
                          authentication: password ? .password : .interactive)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func bar(_ workspace: SessionWindowController) throws -> HorizontalBar {
        let root = try XCTUnwrap(workspace.window?.contentView)
        root.layoutSubtreeIfNeeded()
        return try XCTUnwrap(descendants(root).first { $0.identifier?.rawValue == "Docklark.FavoritesBar" } as? HorizontalBar)
    }
    private func button(_ id: UUID, in workspace: SessionWindowController) throws -> ActionButton {
        try XCTUnwrap(descendants(bar(workspace)).first { $0.identifier?.rawValue == "Docklark.Favorite." + id.uuidString } as? ActionButton)
    }
    private func event(_ view: NSView, type: NSEvent.EventType = .rightMouseDown, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil),
            modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window?.windowNumber ?? 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    private var connectionTitles: [String] {
        ["common.connect", "catalog_manager_controller.properties_2", "catalog_manager_controller.duplicate",
         "catalog_manager_controller.remove_from_favorites", "common.delete_2", "catalog_manager_controller.move_to_folder"].map { L10n.text($0) }
    }
    private func menu(_ id: UUID, in workspace: SessionWindowController) throws -> NSMenu {
        let button = try button(id, in: workspace)
        return try XCTUnwrap(button.menu(for: event(button)))
    }
    private func invoke(_ key: String, in menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.item(withTitle: L10n.text(key)))
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("The connection action did not finish")
    }

    func testTooltipsShowEachSavedConnectionAndRefreshAllFieldsAcrossWindows() throws {
        let (store, passwords, first) = try fixture()
        var a = profile("开发服务器", host: "server.example.test")
        a.group = "默认"
        var b = profile("开发服务器", host: "other.example.test")
        b.username = "operator"; b.port = 2222
        XCTAssertTrue(store.upsert(a)); XCTAssertTrue(store.upsert(b))
        let second = try workspace(store)
        first.open(b, startImmediately: false)
        let folderPrefix = L10n.language == .simplifiedChinese ? "目录：" : "Folder: "
        for workspace in [first, second] {
            XCTAssertEqual(try button(a.id, in: workspace).toolTip,
                "开发服务器\ntester@server.example.test:22\n" + folderPrefix + L10n.text("folder.default") + "\n" + L10n.text("shortcut_drag.favorite_hint"))
            XCTAssertEqual(try button(b.id, in: workspace).toolTip,
                "开发服务器\noperator@other.example.test:2222\n" + folderPrefix + "正式/数据库\n" + L10n.text("shortcut_drag.favorite_hint"))
        }
        let unchanged = try button(b.id, in: first).toolTip
        a.name = "更新后的服务器"; a.host = "updated.example.test"; a.username = "deployer"
        a.port = 2200; a.group = "生产/新目录"
        XCTAssertTrue(store.upsert(a))
        for workspace in [first, second] {
            let button = try button(a.id, in: workspace)
            XCTAssertEqual(button.toolTip, "更新后的服务器\ndeployer@updated.example.test:2200\n" + folderPrefix + "生产/新目录\n" + L10n.text("shortcut_drag.favorite_hint"))
            XCTAssertEqual(button.accessibilityHelp(), button.toolTip)
            XCTAssertEqual(try self.button(b.id, in: workspace).toolTip, unchanged)
        }
        XCTAssertEqual(first.selected?.profile, b)
        XCTAssertEqual(passwords.reads, 0); XCTAssertEqual(passwords.writes, 0)
    }

    func testRightClickAndControlClickUseConnectionMenuWithoutConnectingOrChangingFocus() throws {
        let (store, passwords, workspace) = try fixture(), a = profile()
        XCTAssertTrue(store.upsert(a))
        let button = try button(a.id, in: workspace), bar = try bar(workspace)
        let window = try XCTUnwrap(workspace.window), responder = window.firstResponder, tab = workspace.selectedTabID
        var presented: [NSEvent.EventType] = [], preparations = 0
        button.prepareInvocation = { preparations += 1; return { workspace.connectionActions.connect([a.id]) } }
        button.presentContextMenu = { menu, event, view in
            presented.append(event.type); XCTAssertTrue(view === button)
            XCTAssertEqual(menu.items.map(\.title), self.connectionTitles)
        }
        button.rightMouseDown(with: try event(button))
        button.mouseDown(with: try event(button, type: .leftMouseDown, flags: .control))
        XCTAssertEqual(presented, [.rightMouseDown, .leftMouseDown]); XCTAssertEqual(preparations, 0)
        XCTAssertTrue(workspace.sessions.isEmpty); XCTAssertEqual(workspace.selectedTabID, tab)
        XCTAssertTrue(window.firstResponder === responder); XCTAssertEqual(passwords.reads, 0)
        let emptyMenu = try XCTUnwrap(bar.menu(for: event(bar)))
        XCTAssertEqual(emptyMenu.items.filter { !$0.isSeparatorItem }.map(\.title),
                       WorkspaceRow.allCases.map(\.title) + [L10n.text("workspace.restore_display")])
        XCTAssertTrue(emptyMenu.items.prefix(6).allSatisfy { $0.state == .on })
        try invoke("workspace.row.toolbar", in: emptyMenu)
        XCTAssertFalse(workspace.viewPreferences.isVisible(.toolbar))
        button.performClick(nil)
        XCTAssertEqual(preparations, 1); XCTAssertEqual(workspace.selected?.profile.id, a.id)
        XCTAssertFalse(workspace.hasRunningSession)
    }

    func testMenuTargetsLatestProfileByUUIDInItsOwnWindowAndIgnoresDeletedTarget() throws {
        let (store, _, first) = try fixture(), a = profile(), b = profile(host: "b.example.test")
        XCTAssertTrue(store.upsert(a)); XCTAssertTrue(store.upsert(b))
        let second = try workspace(store), oldMenu = try menu(a.id, in: first)
        var updated = a; updated.name = "已改名"; updated.host = "new.example.test"
        XCTAssertTrue(store.upsert(updated)); XCTAssertTrue(store.modify { $0.connections.reverse() })
        second.window?.makeKeyAndOrderFront(nil)
        try invoke("common.connect", in: oldMenu)
        XCTAssertEqual(first.selected?.profile, updated); XCTAssertTrue(second.sessions.isEmpty)
        let oldButton = try button(a.id, in: first), tabs = first.layout.tabs
        XCTAssertTrue(store.modify { $0.connections.removeAll { $0.id == a.id } })
        var edits = 0; first.connectionActions.presentEditor = { _, _ in edits += 1; return nil }
        for key in ["common.connect", "catalog_manager_controller.properties_2", "catalog_manager_controller.duplicate",
                    "catalog_manager_controller.remove_from_favorites", "common.delete_2", "catalog_manager_controller.move_to_folder"] {
            try invoke(key, in: oldMenu)
        }
        oldButton.performClick(nil)
        XCTAssertEqual(edits, 0); XCTAssertEqual(first.layout.tabs, tabs); XCTAssertEqual(store.value.connections, [b])
    }

    func testMoveAndUnfavoriteRefreshAllWindowsAndManagerWithoutReadingPasswords() async throws {
        let (store, passwords, first) = try fixture(), a = profile(password: true)
        let saved = await store.upsert(ConnectionEdit(profile: a, password: "fixture-secret")); XCTAssertTrue(saved)
        let second = try workspace(store), manager = CatalogManagerController(kind: .connections, store: store)
        defer { manager.window?.close() }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(manager.window?.contentView)).compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let managerMenu = NSMenu(); manager.menuNeedsUpdate(managerMenu)
        XCTAssertEqual(managerMenu.items.map(\.title), connectionTitles)
        let originalReads = passwords.reads, originalWrites = passwords.writes
        let firstMenu = try menu(a.id, in: first)
        first.connectionActions.chooseFolder = { initial in XCTAssertEqual(initial, a.group); return "生产/新目录" }
        try invoke("catalog_manager_controller.move_to_folder", in: firstMenu)
        XCTAssertEqual(store.value.connections[0].group, "生产/新目录")
        XCTAssertTrue(store.value.allConnectionFolders.contains("生产/新目录"))
        for workspace in [first, second] { XCTAssertTrue(try button(a.id, in: workspace).toolTip?.contains("生产/新目录") == true) }
        let moved = store.value
        first.connectionActions.chooseFolder = { _ in nil }; first.connectionActions.move([a.id])
        XCTAssertEqual(store.value, moved)
        var errors = 0; store.reportError = { _, _ in errors += 1 }
        first.connectionActions.chooseFolder = { _ in "../bad" }; first.connectionActions.move([a.id])
        XCTAssertEqual(errors, 1); XCTAssertEqual(store.value, moved)
        try invoke("catalog_manager_controller.remove_from_favorites", in: firstMenu)
        XCTAssertFalse(store.value.connections[0].favorite)
        for workspace in [first, second] {
            XCTAssertFalse(try descendants(bar(workspace)).contains { $0.identifier?.rawValue == "Docklark.Favorite." + a.id.uuidString })
        }
        manager.menuNeedsUpdate(managerMenu)
        XCTAssertNotNil(managerMenu.item(withTitle: L10n.text("catalog_manager_controller.add_to_favorites")))
        // An old "remove" menu must not toggle the connection back into favorites.
        try invoke("catalog_manager_controller.remove_from_favorites", in: firstMenu)
        XCTAssertFalse(store.value.connections[0].favorite)
        XCTAssertEqual(passwords.reads, originalReads); XCTAssertEqual(passwords.writes, originalWrites)
        XCTAssertTrue(passwords.removed.isEmpty); XCTAssertEqual(passwords.values[a.credentialAccount], "fixture-secret")
        XCTAssertEqual(try store.file.load(), store.value)
    }

    func testEditAndCopyKeepPasswordRulesAndOnlyConnectAfterSuccessfulSave() async throws {
        let (store, passwords, workspace) = try fixture(), a = profile(password: true)
        let saved = await store.upsert(ConnectionEdit(profile: a, password: "original")); XCTAssertTrue(saved)
        let actions = workspace.connectionActions
        actions.presentEditor = { current, requiresPassword in
            XCTAssertEqual(current, a); XCTAssertFalse(requiresPassword)
            var edited = current; edited.name = "更新名称"
            return ConnectionEdit(profile: edited, password: nil, connectAfterSave: true)
        }
        await actions.edit(a.id)?.value
        XCTAssertEqual(store.value.connections[0].name, "更新名称")
        XCTAssertEqual(workspace.selected?.profile.name, "更新名称")
        XCTAssertEqual(passwords.values[a.credentialAccount], "original")
        var copy: ConnectionProfile?
        actions.presentEditor = { current, requiresPassword in
            XCTAssertTrue(requiresPassword); XCTAssertNotEqual(current.id, a.id)
            XCTAssertEqual(current.name, "更新名称" + L10n.text("common.copy_2"))
            XCTAssertNil(passwords.values[current.credentialAccount]); copy = current
            return ConnectionEdit(profile: current, password: "copy-secret")
        }
        await actions.duplicate(a.id)?.value
        let copied = try XCTUnwrap(copy)
        XCTAssertEqual(store.value.connections.count, 2); XCTAssertEqual(passwords.values[copied.credentialAccount], "copy-secret")
        XCTAssertEqual(passwords.values[a.credentialAccount], "original")
        XCTAssertEqual(workspace.sessions.count, 1)
        let before = store.value, writes = passwords.writes
        actions.presentEditor = { _, _ in nil }
        XCTAssertNil(actions.edit(a.id)); XCTAssertNil(actions.duplicate(a.id))
        XCTAssertEqual(store.value, before); XCTAssertEqual(passwords.writes, writes)
    }

    func testDeleteCancellationAndFailurePreserveDataAndSuccessOnlyCleansTargetCredential() async throws {
        let (store, passwords, workspace) = try fixture(), a = profile(password: true), b = profile(host: "b.example.test", password: true)
        let savedA = await store.upsert(ConnectionEdit(profile: a, password: "a-secret"))
        let savedB = await store.upsert(ConnectionEdit(profile: b, password: "b-secret"))
        XCTAssertTrue(savedA); XCTAssertTrue(savedB)
        workspace.open(a, startImmediately: false)
        let session = try XCTUnwrap(workspace.selected), actions = workspace.connectionActions
        actions.confirmDeletion = { _ in false }
        XCTAssertNil(actions.remove([a.id])); XCTAssertEqual(store.value.connections.count, 2)
        XCTAssertTrue(passwords.removed.isEmpty)
        let original = store.value, backup = store.file.url.appendingPathExtension("backup")
        try FileManager.default.moveItem(at: store.file.url, to: backup)
        try FileManager.default.createDirectory(at: store.file.url, withIntermediateDirectories: false)
        var errors = 0; store.reportError = { _, _ in errors += 1 }
        actions.confirmDeletion = { count in XCTAssertEqual(count, 1); return true }
        await actions.remove([a.id])?.value
        XCTAssertEqual(errors, 1); XCTAssertEqual(store.value, original); XCTAssertTrue(passwords.removed.isEmpty)
        actions.presentEditor = { current, _ in
            var edit = current; edit.name = "不能保存"
            return ConnectionEdit(profile: edit, password: nil, connectAfterSave: true)
        }
        await actions.edit(a.id)?.value
        XCTAssertEqual(errors, 2); XCTAssertEqual(store.value, original); XCTAssertEqual(workspace.sessions.count, 1)
        try FileManager.default.removeItem(at: store.file.url); try FileManager.default.moveItem(at: backup, to: store.file.url)
        try invoke("common.delete_2", in: menu(a.id, in: workspace))
        try await waitFor { store.value.connections.count == 1 }
        XCTAssertEqual(store.value.connections, [b]); XCTAssertEqual(passwords.removed, [a.credentialAccount])
        XCTAssertNil(passwords.values[a.credentialAccount]); XCTAssertEqual(passwords.values[b.credentialAccount], "b-secret")
        XCTAssertTrue(workspace.session(session.id) === session); XCTAssertNotEqual(session.state, .closed)
    }

    func testDialogsAndQueuedActionsCannotResurrectDeletedConnectionsOrRunAfterClose() async throws {
        let (store, passwords, workspace) = try fixture(), a = profile()
        XCTAssertTrue(store.upsert(a))
        let actions = workspace.connectionActions, oldMenu = try menu(a.id, in: workspace)
        actions.presentEditor = { current, _ in
            XCTAssertTrue(store.modify { $0.connections.removeAll() })
            return ConnectionEdit(profile: current, password: nil)
        }
        await actions.edit(a.id)?.value
        XCTAssertTrue(store.value.connections.isEmpty)
        XCTAssertTrue(store.upsert(a))
        actions.presentEditor = { current, _ in ConnectionEdit(profile: current, password: nil, connectAfterSave: true) }
        var release: CheckedContinuation<Void, Never>?
        let lock = Task { try await store.performPasswordMaintenance { await withCheckedContinuation { release = $0 } } }
        try await waitFor { release != nil }
        let edit = actions.edit(a.id)
        actions.confirmDeletion = { _ in true }
        let deletion = actions.remove([a.id])
        await Task.yield(); workspace.window?.close()
        release?.resume(); try await lock.value; await edit?.value; await deletion?.value
        XCTAssertEqual(store.value.connections, [a]); XCTAssertTrue(workspace.sessions.isEmpty)
        XCTAssertEqual(passwords.reads, 0); XCTAssertTrue(passwords.removed.isEmpty)
        var dialogs = 0
        actions.presentEditor = { _, _ in dialogs += 1; return nil }
        actions.confirmDeletion = { _ in dialogs += 1; return true }
        actions.chooseFolder = { _ in dialogs += 1; return "其他" }
        for key in ["common.connect", "catalog_manager_controller.properties_2", "catalog_manager_controller.duplicate",
                    "catalog_manager_controller.remove_from_favorites", "common.delete_2", "catalog_manager_controller.move_to_folder"] {
            try invoke(key, in: oldMenu)
        }
        XCTAssertEqual(dialogs, 0); XCTAssertEqual(store.value.connections, [a])
    }

    func testManagerMenusCaptureSelectionAndKeepBatchActions() throws {
        let (store, _, _) = try fixture(), a = profile(), b = profile(host: "b.example.test")
        XCTAssertTrue(store.upsert(a)); XCTAssertTrue(store.upsert(b))
        let manager = CatalogManagerController(kind: .connections, store: store)
        defer { manager.window?.close() }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(manager.window?.contentView)).compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let single = NSMenu(); manager.menuNeedsUpdate(single)
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        var connections: [UUID] = []; manager.onConnect = { connections.append($0.id) }
        try invoke("common.connect", in: single); XCTAssertEqual(connections, [a.id])
        table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        let multiple = NSMenu(); manager.menuNeedsUpdate(multiple)
        XCTAssertFalse(try XCTUnwrap(multiple.item(withTitle: L10n.text("catalog_manager_controller.properties_2"))).isEnabled)
        XCTAssertFalse(try XCTUnwrap(multiple.item(withTitle: L10n.text("catalog_manager_controller.duplicate"))).isEnabled)
        manager.connectionActions.confirmMultipleConnections = { count in XCTAssertEqual(count, 2); return true }
        try invoke("common.connect", in: multiple); XCTAssertEqual(connections, [a.id, a.id, b.id])
        try invoke("catalog_manager_controller.remove_from_favorites", in: multiple)
        XCTAssertTrue(store.value.connections.allSatisfy { !$0.favorite })
        manager.window?.close(); try invoke("common.connect", in: single)
        XCTAssertEqual(connections.count, 3)
        manager.showWindow(nil); try invoke("common.connect", in: manager.connectionActions.menu(for: [b.id]))
        XCTAssertEqual(connections.last, b.id)
    }

    private func menu(at point: NSPoint, in workspace: SessionWindowController) throws -> NSMenu {
        let window = try XCTUnwrap(workspace.window), root = try XCTUnwrap(window.contentView)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        var hit = root.hitTest(root.convert(point, from: nil))
        while let view = hit {
            if let menu = view.menu(for: event) { return menu }
            hit = view.superview
        }
        throw ConfigurationError("No context menu at the hit-tested location")
    }
    func testHitTestingKeepsBackgroundAndScrolledButtonsSeparate() throws {
        let (store, _, workspace) = try fixture(), a = profile("开发服务器"), b = profile("日志中心", host: "logs.example.test")
        XCTAssertTrue(store.upsert(a)); XCTAssertTrue(store.upsert(b))
        let bar = try bar(workspace), first = try button(a.id, in: workspace), second = try button(b.id, in: workspace)
        let center = first.convert(NSPoint(x: first.bounds.midX, y: first.bounds.midY), to: nil)
        XCTAssertEqual(try menu(at: center, in: workspace).items.map(\.title), connectionTitles)
        let end = second.convert(NSPoint(x: second.bounds.maxX + 20, y: second.bounds.midY), to: nil)
        XCTAssertEqual(try menu(at: end, in: workspace).items.first?.title, WorkspaceRow.favorites.title)
        let gap = first.superview!.convert(NSPoint(x: (first.frame.maxX + second.frame.minX) / 2, y: first.frame.midY), to: nil)
        XCTAssertLessThan(first.frame.maxX, second.frame.minX)
        XCTAssertEqual(try menu(at: gap, in: workspace).items.first?.title, WorkspaceRow.favorites.title)
        for index in 0..<25 { XCTAssertTrue(store.upsert(profile("服务器 \(index)", host: "server-\(index).example.test"))) }
        workspace.window?.setContentSize(NSSize(width: 850, height: 650)); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        bar.scrollHorizontally(by: 500); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        let visible = try XCTUnwrap(descendants(bar).compactMap { $0 as? ActionButton }.first { $0.visibleRect.width > 30 })
        let point = visible.convert(NSPoint(x: visible.visibleRect.midX, y: visible.visibleRect.midY), to: nil)
        XCTAssertEqual(try menu(at: point, in: workspace).items.map(\.title), connectionTitles)
        XCTAssertTrue(workspace.sessions.isEmpty)
    }

}
