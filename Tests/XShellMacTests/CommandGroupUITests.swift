import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class CommandGroupUITests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func temporaryURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkCommandGroups-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("catalog.json")
    }

    private func store(_ commands: [QuickCommand] = []) throws -> CatalogStore {
        _ = NSApplication.shared
        let store = CatalogStore(url: try temporaryURL())
        store.reportError = { title, detail in XCTFail("Unexpected error: \(title): \(detail)") }
        if !commands.isEmpty { XCTAssertTrue(store.modify { $0.commands = commands }) }
        return store
    }

    private func manager(_ store: CatalogStore) -> CatalogManagerController {
        let manager = CatalogManagerController(kind: .commands, store: store)
        addTeardownBlock { @MainActor in manager.window?.close() }
        return manager
    }

    private func view<T: NSView>(_ type: T.Type, in manager: CatalogManagerController, id: String? = nil) throws -> T {
        let root = try XCTUnwrap(manager.window?.contentView)
        return try XCTUnwrap(descendants(root).compactMap { $0 as? T }.first { id == nil || $0.identifier?.rawValue == id })
    }

    private func table(_ manager: CatalogManagerController) throws -> NSTableView {
        try view(NSTableView.self, in: manager, id: "Docklark.CatalogEntries")
    }

    private func button(_ key: String, in manager: CatalogManagerController) throws -> ActionButton {
        let root = try XCTUnwrap(manager.window?.contentView)
        return try XCTUnwrap(descendants(root).compactMap { $0 as? ActionButton }.first { $0.title == L10n.text(key) })
    }

    private func select(_ group: String?, in manager: CatalogManagerController) throws {
        let outline = try view(NSOutlineView.self, in: manager)
        let row: Int
        if let group { row = try XCTUnwrap(manager.store.value.allCommandGroups.firstIndex(of: group)) + 1 }
        else { row = 0 }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    private func search(_ text: String, in manager: CatalogManagerController) throws {
        try view(NSSearchField.self, in: manager).stringValue = text
        manager.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    }

    func testLegacyLoadDoesNotWriteAndDeletingLastCommandRetainsGroupOnDisk() throws {
        let url = try temporaryURL()
        let original = Data(#"{"schemaVersion":1,"connections":[],"commands":[{"id":"00000000-0000-0000-0000-000000000001","name":"old","group":" old/group ","text":"pwd","mode":"preview","dangerous":false}]}"#.utf8)
        try original.write(to: url)
        let store = CatalogStore(url: url)
        XCTAssertNil(store.loadError)
        let manager = manager(store)
        XCTAssertEqual(try table(manager).numberOfRows, 1)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(store.modify { $0.commands.removeAll() })
        let restored = try store.file.load()
        XCTAssertTrue(restored.commands.isEmpty)
        XCTAssertTrue(restored.commandGroups.contains(" old/group "))
        XCTAssertEqual(restored.schemaVersion, 1)
        XCTAssertEqual(try view(NSOutlineView.self, in: manager).numberOfRows, 3)
    }

    func testSidebarIsFlatAndSearchOnlyMatchesSelectedGroup() throws {
        let store = try store([QuickCommand(name: "A", group: "production", text: "pwd"),
            QuickCommand(name: "B", group: "production/db", text: "pwd"), QuickCommand(name: "C", group: "test", text: "ls")])
        XCTAssertTrue(store.modify { try $0.addCommandGroup("empty") })
        let manager = manager(store), outline = try view(NSOutlineView.self, in: manager)
        XCTAssertEqual(outline.numberOfRows, 6)
        for row in 0..<outline.numberOfRows { XCTAssertFalse(outline.isExpandable(outline.item(atRow: row))) }
        try select("production", in: manager)
        XCTAssertEqual(try table(manager).numberOfRows, 1)
        try search("ls", in: manager)
        XCTAssertEqual(try table(manager).numberOfRows, 0)
        try select("test", in: manager)
        XCTAssertEqual(try table(manager).numberOfRows, 1)
        try select("empty", in: manager)
        XCTAssertEqual(try table(manager).numberOfRows, 0)
        try search("", in: manager); try select(nil, in: manager)
        XCTAssertEqual(try table(manager).numberOfRows, 3)
    }

    func testConnectionTransactionReceivesOriginalSnapshotBeforeGroupRetention() async throws {
        let store = try store(), before = store.value
        XCTAssertTrue(before.commandGroups.isEmpty)
        let saved = await store.modifyConnections { catalog in
            XCTAssertEqual(catalog, before)
            catalog.connections.append(ConnectionProfile(name: "test", host: "example.test", username: "tester", authentication: .interactive))
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(store.value.connections.count, 1)
        XCTAssertEqual(try store.file.load(), store.value)
    }

    func testCreateRenameAndDeleteEmptyGroupAndProtectDefault() throws {
        let store = try store(), manager = manager(store)
        manager.requestCommandGroupName = { existing in XCTAssertNil(existing); return " 组一 " }
        try button("command_groups.new", in: manager).performClick(nil)
        XCTAssertTrue(store.value.commandGroups.contains("组一"))
        XCTAssertTrue(try button("command_groups.rename", in: manager).isEnabled)
        manager.requestCommandGroupName = { existing in XCTAssertEqual(existing, "组一"); return "组二" }
        try button("command_groups.rename", in: manager).performClick(nil)
        XCTAssertFalse(store.value.allCommandGroups.contains("组一"))
        let outline = try view(NSOutlineView.self, in: manager)
        XCTAssertEqual(outline.selectedRow, try XCTUnwrap(store.value.allCommandGroups.firstIndex(of: "组二")) + 1)
        manager.confirmEmptyCommandGroupDeletion = { XCTAssertEqual($0, "组二"); return true }
        try button("command_groups.delete", in: manager).performClick(nil)
        XCTAssertEqual(store.value.allCommandGroups, ["常用"])
        XCTAssertEqual(outline.selectedRow, 1)
        XCTAssertFalse(try button("command_groups.rename", in: manager).isEnabled)
        XCTAssertFalse(try button("command_groups.delete", in: manager).isEnabled)
        XCTAssertEqual(try store.file.load(), store.value)
    }

    func testMultiSelectionSupportsMoveAndDeleteButNotEditingOrDuplicating() throws {
        let original = [QuickCommand(name: "first", group: "A", text: "pwd", mode: .execute, dangerous: true),
            QuickCommand(name: "second", group: "A", text: "ls"), QuickCommand(name: "third", group: "B", text: "date", mode: .send)]
        let store = try store(original), manager = manager(store), table = try table(manager)
        table.selectRowIndexes(IndexSet([0, 2]), byExtendingSelection: false)
        XCTAssertFalse(try button("catalog_manager_controller.properties", in: manager).isEnabled)
        XCTAssertFalse(try button("common.duplicate", in: manager).isEnabled)
        XCTAssertFalse(try button("catalog_manager_controller.edit_command", in: manager).isEnabled)
        XCTAssertTrue(try button("command_groups.move", in: manager).isEnabled)
        let menu = NSMenu(); manager.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.map(\.isEnabled), [false, false, true, true])
        manager.chooseCommandGroup = { groups, _, detail, _ in
            XCTAssertTrue(groups.contains("常用")); XCTAssertTrue(detail.contains("2")); return "常用"
        }
        try button("command_groups.move", in: manager).performClick(nil)
        for index in original.indices {
            var expected = original[index]
            if index != 1 { expected.group = "常用" }
            XCTAssertEqual(store.value.commands[index], expected)
        }
        manager.confirmCommandDeletion = { XCTAssertEqual($0, 2); return true }
        try button("common.delete", in: manager).performClick(nil)
        XCTAssertEqual(store.value.commands, [original[1]])
        XCTAssertTrue(store.value.allCommandGroups.contains("B"))
    }

    func testDeletingFilteredGroupMigratesAllMembersAndSelectsDestination() throws {
        let original = [QuickCommand(name: "visible", group: "A", text: "pwd"), QuickCommand(name: "hidden", group: "A", text: "ls")]
        let store = try store(original)
        XCTAssertTrue(store.modify { try $0.addCommandGroup("B") })
        let manager = manager(store)
        try select("A", in: manager); try search("visible", in: manager)
        XCTAssertEqual(try table(manager).numberOfRows, 1)
        manager.chooseCommandGroup = { groups, _, detail, _ in
            XCTAssertFalse(groups.contains("A")); XCTAssertTrue(groups.contains("B"))
            XCTAssertTrue(detail.contains("2")); return nil
        }
        let before = store.value
        try button("command_groups.delete", in: manager).performClick(nil)
        XCTAssertEqual(store.value, before)
        manager.chooseCommandGroup = { _, _, _, _ in "B" }
        try button("command_groups.delete", in: manager).performClick(nil)
        XCTAssertEqual(store.value.commands.map(\.group), ["B", "B"])
        XCTAssertEqual(store.value.commands.map(\.id), original.map(\.id))
        XCTAssertFalse(store.value.allCommandGroups.contains("A"))
        let outline = try view(NSOutlineView.self, in: manager)
        XCTAssertEqual(outline.selectedRow, try XCTUnwrap(store.value.allCommandGroups.firstIndex(of: "B")) + 1)
        try search("", in: manager)
        XCTAssertEqual(try table(manager).numberOfRows, 2)
    }

    func testInvalidRenameAndFailedSaveKeepDataSelectionAndOtherWindowsUnchanged() throws {
        let store = try store([QuickCommand(name: "cmd", group: "A", text: "pwd")])
        XCTAssertTrue(store.modify { try $0.addCommandGroup("B") })
        let first = manager(store), second = manager(store)
        try select("A", in: first); try select("A", in: second)
        let before = store.value, bytes = try Data(contentsOf: store.file.url)
        var errors = 0, notifications = 0
        store.reportError = { _, _ in errors += 1 }; store.onChange = { notifications += 1 }
        first.requestCommandGroupName = { _ in "B" }
        try button("command_groups.rename", in: first).performClick(nil)
        XCTAssertEqual(store.value, before); XCTAssertEqual(try Data(contentsOf: store.file.url), bytes)
        let backup = store.file.url.appendingPathExtension("backup")
        try FileManager.default.moveItem(at: store.file.url, to: backup)
        try FileManager.default.createDirectory(at: store.file.url, withIntermediateDirectories: false)
        first.requestCommandGroupName = { _ in "C" }
        try button("command_groups.rename", in: first).performClick(nil)
        XCTAssertEqual(store.value, before); XCTAssertEqual(try Data(contentsOf: backup), bytes)
        XCTAssertEqual(errors, 2); XCTAssertEqual(notifications, 0)
        XCTAssertEqual(try view(NSOutlineView.self, in: first).selectedRow, 2)
        XCTAssertEqual(try view(NSOutlineView.self, in: second).selectedRow, 2)
        XCTAssertEqual(try table(second).numberOfRows, 1)
    }

    func testGroupReorderingSwapsVisibleNeighborsWithoutMovingOtherGroups() throws {
        let original = [QuickCommand(name: "first", group: "A", text: "pwd"), QuickCommand(name: "other", group: "B", text: "ls"),
            QuickCommand(name: "last", group: "A", text: "date")]
        let store = try store(original), manager = manager(store), table = try table(manager)
        try select("A", in: manager); table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertFalse(try button("catalog_manager_controller.move_up", in: manager).isEnabled)
        try button("catalog_manager_controller.move_down", in: manager).performClick(nil)
        XCTAssertEqual(store.value.commands, [original[2], original[1], original[0]])
        XCTAssertEqual(table.selectedRow, 1)
        try search("first", in: manager)
        XCTAssertFalse(try button("catalog_manager_controller.move_up", in: manager).isEnabled)
        try button("catalog_manager_controller.move_up", in: manager).handler?()
        XCTAssertEqual(store.value.commands, [original[2], original[1], original[0]])
        try search("", in: manager); try select(nil, in: manager)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try button("catalog_manager_controller.move_down", in: manager).performClick(nil)
        XCTAssertEqual(store.value.commands, [original[1], original[2], original[0]])
    }

    func testEditorUsesExistingAndDefaultGroupsAndRetainsMetadata() throws {
        let existing = QuickCommand(name: "saved", group: " saved/group ", text: "echo test", mode: .send, dangerous: true)
        let store = try store([existing])
        XCTAssertTrue(store.modify { try $0.addCommandGroup("empty") })
        let newEditor = QuickCommandEditorController(store: store, defaultGroup: "empty")
        XCTAssertEqual(newEditor.selectedGroup, "empty")
        XCTAssertEqual(QuickCommandEditorController(store: store).selectedGroup, "常用")
        XCTAssertEqual(QuickCommandEditorController(store: store, defaultGroup: "missing").selectedGroup, "常用")
        let editor = QuickCommandEditorController(store: store, existing: existing, defaultGroup: "empty")
        XCTAssertEqual(editor.selectedGroup, existing.group)
        editor.runModal = { _ in .alertFirstButtonReturn }
        XCTAssertEqual(editor.run(), existing)
        XCTAssertEqual(editor.groupPicker.itemArray.compactMap { $0.representedObject as? String }, store.value.allCommandGroups)
    }

    func testEditorCreateGroupButtonPersistsEmptyGroupEvenWhenCommandIsCancelled() throws {
        let store = try store(), editor = QuickCommandEditorController(store: store)
        editor.nameField.stringValue = "unsaved"; editor.commandText.string = "pwd"
        editor.requestGroupName = { _ in " 新组 " }
        let add = try XCTUnwrap(descendants(try XCTUnwrap(editor.alert.accessoryView)).compactMap { $0 as? ActionButton }.first)
        add.performClick(nil)
        XCTAssertEqual(editor.selectedGroup, "新组")
        editor.runModal = { _ in .alertSecondButtonReturn }
        XCTAssertNil(editor.run())
        let restored = try store.file.load()
        XCTAssertTrue(restored.commands.isEmpty); XCTAssertTrue(restored.commandGroups.contains("新组"))
        var errors = 0; store.reportError = { _, _ in errors += 1 }
        XCTAssertFalse(editor.createGroup("新组"))
        XCTAssertEqual(errors, 1); XCTAssertEqual(editor.selectedGroup, "新组")
    }

    func testEditorRejectsAGroupRemovedWhileOpenAndRefreshesChoices() throws {
        let store = try store(); XCTAssertTrue(store.modify { try $0.addCommandGroup("temporary") })
        let editor = QuickCommandEditorController(store: store, defaultGroup: "temporary")
        editor.nameField.stringValue = "cmd"; editor.commandText.string = "pwd"
        XCTAssertTrue(store.modify { try $0.removeCommandGroup("temporary", movingCommandsTo: "常用") })
        var shown = 0, errors = 0
        editor.runModal = { _ in shown += 1; return shown == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn }
        editor.reportError = { _, _ in errors += 1 }
        XCTAssertNil(editor.run()); XCTAssertEqual(errors, 1)
        XCTAssertEqual(editor.selectedGroup, "常用")
        XCTAssertTrue(store.value.commands.isEmpty)
    }

    func testManagersAndWorkspaceRefreshAndUseRawGroupIdentity() throws {
        let allTitle = L10n.text("workspace_command_controller.all_commands")
        let store = try store([QuickCommand(name: "first", group: "A", text: "pwd"), QuickCommand(name: "second", group: allTitle, text: "date")])
        let first = manager(store), second = manager(store)
        let suite = "Docklark.CommandGroups." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            showsStartPage: false, viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        defer { workspace.window?.close() }
        let picker = try XCTUnwrap(descendants(workspace.commandController.quickCommandsBar).compactMap { $0 as? NSPopUpButton }.first {
            $0.identifier?.rawValue == "Docklark.Workspace.CommandGroups"
        })
        XCTAssertEqual(picker.itemArray.filter { $0.title == allTitle }.count, 2)
        XCTAssertNil(picker.selectedItem?.representedObject)
        try select("A", in: first); try select("A", in: second)
        picker.select(try XCTUnwrap(picker.itemArray.first { $0.representedObject as? String == "A" }))
        first.requestCommandGroupName = { _ in "renamed" }
        try button("command_groups.rename", in: first).performClick(nil)
        XCTAssertTrue(store.value.allCommandGroups.contains("renamed"))
        XCTAssertEqual(try table(first).numberOfRows, 1)
        XCTAssertEqual(try view(NSOutlineView.self, in: second).selectedRow, 0)
        XCTAssertEqual(try table(second).numberOfRows, 2)
        XCTAssertNil(picker.selectedItem?.representedObject)
        XCTAssertTrue(store.modify { try $0.addCommandGroup("new empty group") })
        XCTAssertTrue(picker.itemArray.contains { $0.representedObject as? String == "new empty group" })
        let duplicateTitles = NSPopUpButton(frame: .zero, pullsDown: false)
        CommandGroupDialogs.populate(duplicateTitles, groups: ["常用", "Common"], selected: "Common")
        XCTAssertEqual(duplicateTitles.numberOfItems, 2)
        XCTAssertEqual(duplicateTitles.selectedItem?.representedObject as? String, "Common")
    }

    func testLocalizedManagerEditorAndDeleteDialogLayoutAndScreenshots() async throws {
        let store = try store([QuickCommand(name: "System status", group: "Production", text: "uptime", mode: .execute),
            QuickCommand(name: "Disk usage", group: "Production", text: "df -h"), QuickCommand(name: "List files", text: "ls -lah")])
        XCTAssertTrue(store.modify { try $0.addCommandGroup("Empty group") })
        let manager = manager(store)
        manager.window?.setContentSize(NSSize(width: 1000, height: 640))
        try select("Production", in: manager)
        try await capture(try XCTUnwrap(manager.window), name: "manager")
        let root = try XCTUnwrap(manager.window?.contentView)
        let table = try table(manager)
        let viewport = try XCTUnwrap(table.enclosingScrollView).documentVisibleRect
        XCTAssertLessThanOrEqual(table.rect(ofColumn: table.numberOfColumns - 1).maxX, viewport.maxX + 1,
            "table=\(table.frame), viewport=\(viewport), columns=\(table.tableColumns.map { ($0.identifier.rawValue, $0.width, $0.minWidth) })")
        for button in descendants(root).compactMap({ $0 as? ActionButton }) {
            XCTAssertGreaterThanOrEqual(button.bounds.width + 1, button.intrinsicContentSize.width, button.title)
        }
        let editor = QuickCommandEditorController(store: store, defaultGroup: "Production")
        editor.nameField.stringValue = "Service status"; editor.commandText.string = "systemctl status app"
        editor.alert.layout(); defer { editor.alert.window.orderOut(nil) }
        try await capture(editor.alert.window, name: "editor")
        XCTAssertGreaterThan(editor.groupPicker.bounds.width, 200)
        let alert = CommandGroupDialogs.destinationAlert(store.value.allCommandGroups.filter { $0 != "Production" },
            title: L10n.text("command_groups.delete_title", "Production"), detail: L10n.plural("command_groups.delete_detail", count: 2),
            accept: L10n.text("command_groups.delete_accept"))
        alert.layout(); defer { alert.window.orderOut(nil) }
        XCTAssertEqual((alert.accessoryView as? NSPopUpButton)?.selectedItem?.representedObject as? String, "常用")
        try await capture(alert.window, name: "delete-group")
    }

    private func capture(_ window: NSWindow, name: String) async throws {
        window.appearance = NSAppearance(named: .darkAqua)
        window.makeKeyAndOrderFront(nil)
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        guard let path = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Native materials are composed by WindowServer and are missing from cacheDisplay snapshots.
        try await Task.sleep(for: .milliseconds(250))
        let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", directory.appendingPathComponent(name + "-" + L10n.language.rawValue + ".png").path]
        try capture.run(); capture.waitUntilExit()
        XCTAssertEqual(capture.terminationStatus, 0, "Capturing UI evidence requires screen-recording permission.")
    }
}
