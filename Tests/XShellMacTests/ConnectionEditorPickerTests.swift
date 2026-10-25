import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ConnectionEditorPickerTests: XCTestCase {
    private func fixture() throws -> (CatalogStore, SSHKeyLibrary, URL) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-pickers-\(UUID())")
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        store.reportError = { _, _ in }
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (store, SSHKeyLibrary(directory: directory.appendingPathComponent("Keys")), directory)
    }
    private func invoke(_ item: NSMenuItem) throws {
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testSplitButtonSeparatesDirectActionMenuAndCancellation() throws {
        _ = NSApplication.shared
        var connections = 0, folders = 0, menus = 0
        let button = ConnectionNewButton(createConnection: { connections += 1 }, createFolder: { folders += 1 })
        button.showMenu = { menu, _ in
            menus += 1
            XCTAssertEqual(menu.items.map(\.title), [L10n.text("common.new_connection"), L10n.text("connection_editor.new_folder")])
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        button.sizeToFit(); button.frame.origin = NSPoint(x: 16, y: 40)
        window.contentView?.addSubview(button); window.makeKeyAndOrderFront(nil)
        let cell = try XCTUnwrap(button.accessibilityChildren()?.first as? any NSAccessibilityProtocol)
        let segments = try XCTUnwrap(cell.accessibilityChildren())
        let left = try XCTUnwrap(segments.first as? any NSAccessibilityProtocol)
        let right = try XCTUnwrap(segments.last as? any NSAccessibilityProtocol)
        // Momentary segments reset selection; verify delivered actions, not the AX return value.
        _ = left.accessibilityPerformPress()
        XCTAssertEqual(connections, 1); XCTAssertEqual(menus, 0); XCTAssertEqual(folders, 0)
        _ = right.accessibilityPerformPress()
        XCTAssertEqual(connections, 1); XCTAssertEqual(menus, 1); XCTAssertEqual(folders, 0)
        try invoke(button.creationMenu.items[0]); try invoke(button.creationMenu.items[1])
        XCTAssertEqual(connections, 2); XCTAssertEqual(folders, 1)
    }

    func testNewFolderPersistsAfterCancellingNewAndExistingConnectionsAndRefreshesManager() throws {
        let (store, library, _) = try fixture()
        let original = ConnectionProfile(name: "original", host: "example.invalid", username: "user", authentication: .interactive)
        XCTAssertTrue(store.upsert(original))
        let manager = CatalogManagerController(kind: .connections, store: store)
        defer { manager.window?.close() }
        let outline = try XCTUnwrap(descendants(try XCTUnwrap(manager.window?.contentView)).compactMap { $0 as? NSOutlineView }.first)
        let previousRows = outline.numberOfRows
        for existing in [nil, original] {
            let editor = ConnectionEditorController(store: store, existing: existing, keyLibrary: library)
            let path = existing == nil ? "生产/数据库" : "测试/数据库"
            editor.nameField.stringValue = "unsaved name"
            editor.groupPicker.requestFolder = { _, _ in " \(path) " }
            let action = try XCTUnwrap(editor.groupPicker.lastItem)
            editor.groupPicker.select(action); try invoke(action)
            XCTAssertEqual(editor.selectedGroupPath, path)
            XCTAssertEqual(editor.nameField.stringValue, "unsaved name")
            let cancel = try XCTUnwrap(descendants(try XCTUnwrap(editor.window?.contentView)).compactMap { $0 as? ActionButton }
                .first { $0.title == L10n.text("common.cancel") })
            cancel.performClick(nil)
            XCTAssertNil(editor.result)
            XCTAssertTrue(try store.file.load().connectionFolders.contains(path))
            editor.window?.close()
        }
        XCTAssertEqual(store.value.connections, [original])
        XCTAssertGreaterThan(outline.numberOfRows, previousRows)
        XCTAssertEqual(descendants(try XCTUnwrap(manager.window?.contentView)).compactMap { $0 as? ConnectionNewButton }.count, 1)
    }

    func testCancelledDuplicateInvalidAndFailedFolderCreationPreserveSelectionAndCatalog() throws {
        let (store, _, directory) = try fixture()
        let picker = ConnectionFolderPicker(store: store, selected: "默认")
        XCTAssertTrue(picker.createFolder("保留"))
        let before = try Data(contentsOf: store.file.url)
        picker.requestFolder = { _, _ in nil }
        let action = try XCTUnwrap(picker.lastItem); picker.select(action); try invoke(action)
        XCTAssertEqual(picker.selectedPath, "保留")
        XCTAssertEqual(picker.selectedItem?.representedObject as? String, "保留")
        for invalid in ["保留", "", "a//b", "a/../b"] { XCTAssertFalse(picker.createFolder(invalid)) }
        XCTAssertEqual(try Data(contentsOf: store.file.url), before)
        try FileManager.default.removeItem(at: store.file.url)
        try FileManager.default.createDirectory(at: store.file.url, withIntermediateDirectories: false)
        XCTAssertFalse(picker.createFolder("写入失败")); XCTAssertEqual(picker.selectedPath, "保留")
        XCTAssertFalse(store.value.allConnectionFolders.contains("写入失败"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
    }

    func testLocalizedDuplicateFolderTitlesKeepRawIdentitiesAndLegacyPath() throws {
        let (store, _, _) = try fixture()
        XCTAssertTrue(store.modify {
            $0.connectionFolders = ["默认", "Default"]
            $0.connections = [ConnectionProfile(name: "legacy", host: "example.invalid", username: "user", group: "legacy//folder", authentication: .interactive)]
        })
        let picker = ConnectionFolderPicker(store: store, selected: "Default")
        XCTAssertEqual(picker.selectedPath, "Default")
        XCTAssertNotNil(picker.itemArray.first { $0.representedObject as? String == "默认" })
        let legacy = try XCTUnwrap(picker.itemArray.first { $0.representedObject as? String == "legacy//folder" })
        picker.select(legacy); picker.selectionChanged(); picker.refresh()
        XCTAssertEqual(picker.selectedPath, "legacy//folder")
    }

    func testPrivateKeySelectionUsesPathsFiltersPublicKeysAndDistinguishesNames() throws {
        let (_, library, _) = try fixture()
        let first = try library.generate(name: "同名私钥", algorithm: .ed25519, comment: "test", passphrase: "")
        let second = try library.generate(name: "同名私钥", algorithm: .ed25519, comment: "test", passphrase: "")
        let publicKey = try library.importKey(from: library.privateKeyURL(first).appendingPathExtension("pub"), name: "仅公钥", privateKey: false)
        let picker = ConnectionPrivateKeyPicker(library: library, selected: "")
        let choices = picker.itemArray.filter { ($0.representedObject as? String)?.isEmpty == false }
        XCTAssertEqual(choices.count, 2); XCTAssertEqual(Set(choices.map(\.title)).count, 2)
        XCTAssertFalse(choices.contains { $0.representedObject as? String == library.privateKeyURL(publicKey).path })
        XCTAssertEqual(picker.selectedPath, "")
        for key in [second, first] {
            let path = library.privateKeyURL(key).path
            picker.select(try XCTUnwrap(choices.first { $0.representedObject as? String == path }))
            picker.selectionChanged(); XCTAssertEqual(picker.selectedPath, path)
            XCTAssertTrue(picker.toolTip?.contains(path) == true)
        }
        picker.selectPath(""); XCTAssertEqual(picker.titleOfSelectedItem, L10n.text("connection_editor.choose_private_key"))
    }

    func testKeyRefreshPreservesExternalSelectionAndRejectsUnreadableManagedKeys() throws {
        let (_, library, _) = try fixture()
        let external = "/tmp/external private key"
        let picker = ConnectionPrivateKeyPicker(library: library, selected: external)
        XCTAssertEqual(picker.toolTip, external)
        let record = try library.generate(name: "新增私钥", algorithm: .ed25519, comment: "test", passphrase: "")
        picker.menuNeedsUpdate(try XCTUnwrap(picker.menu))
        XCTAssertEqual(picker.selectedPath, external)
        let path = library.privateKeyURL(record)
        let choice = try XCTUnwrap(picker.itemArray.first { $0.representedObject as? String == path.path })
        try FileManager.default.removeItem(at: path)
        var errors = 0; picker.reportError = { _, _ in errors += 1 }
        picker.select(choice); picker.selectionChanged()
        XCTAssertEqual(errors, 1); XCTAssertEqual(picker.selectedPath, external)
        try Data("invalid metadata".utf8).write(to: path.deletingLastPathComponent().appendingPathComponent("metadata.json"))
        picker.refresh()
        XCTAssertEqual(picker.selectedPath, external)
        XCTAssertTrue(picker.itemTitles.contains(L10n.text("ssh_key_manager_controller.unable_to_read_key_library")))
    }

    func testDirectKeySelectionSavesAndAuthenticationSwitchingKeepsDraftChoice() throws {
        let (store, library, _) = try fixture()
        let record = try library.generate(name: "测试私钥", algorithm: .ed25519, comment: "test", passphrase: "")
        let editor = ConnectionEditorController(store: store, keyLibrary: library)
        defer { editor.window?.close() }
        editor.nameField.stringValue = "test"; editor.hostField.stringValue = "example.invalid"; editor.userField.stringValue = "user"
        let path = library.privateKeyURL(record).path
        editor.authenticationPicker.selectItem(at: 1); editor.authenticationChanged()
        editor.keyPicker.select(try XCTUnwrap(editor.keyPicker.itemArray.first { $0.representedObject as? String == path }))
        editor.keyPicker.selectionChanged()
        for index in [0, 1] {
            editor.authenticationPicker.selectItem(at: index); editor.authenticationChanged()
            XCTAssertEqual(editor.keyPicker.isEnabled, index == 1)
            XCTAssertEqual(editor.keyPicker.selectedPath, path)
        }
        let root = try XCTUnwrap(editor.window?.contentView)
        let save = try XCTUnwrap(descendants(root).compactMap { $0 as? ActionButton }.first { $0.title == L10n.text("common.save") })
        save.performClick(nil)
        XCTAssertEqual(editor.result?.profile.identityFile, path)
        XCTAssertEqual(editor.result?.profile.authentication, .privateKey)
        XCTAssertTrue(store.value.connections.isEmpty)
    }

    func testLocalizedEditorAndManagerLayoutsWithLongNames() async throws {
        let (store, library, _) = try fixture()
        let record = try library.generate(name: "Production / 生产服务器 — ED25519", algorithm: .ed25519, comment: "test", passphrase: "")
        XCTAssertTrue(store.modify { try $0.addConnectionFolder("Production生产环境/Database数据库") })
        let manager = CatalogManagerController(kind: .connections, store: store)
        let editor = ConnectionEditorController(store: store, defaultGroup: "Production生产环境/Database数据库", keyLibrary: library)
        defer { editor.window?.close(); manager.window?.close() }
        editor.nameField.stringValue = "Production server / 生产服务器"
        editor.hostField.stringValue = "server.example.invalid"; editor.userField.stringValue = "operator"
        editor.authenticationPicker.selectItem(at: 1); editor.authenticationChanged()
        editor.keyPicker.selectPath(library.privateKeyURL(record).path)
        editor.categoryTabs.selectTabViewItem(at: 1)
        let editorWindow = try XCTUnwrap(editor.window), managerWindow = try XCTUnwrap(manager.window)
        managerWindow.setContentSize(NSSize(width: managerWindow.minSize.width, height: 500))
        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for (name, window) in [("connection", editorWindow), ("manager", managerWindow)] {
                window.appearance = NSAppearance(named: appearance)
                window.makeKeyAndOrderFront(nil)
                let root = try XCTUnwrap(window.contentView); root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
                if window === editorWindow {
                    XCTAssertGreaterThan(editor.keyPicker.bounds.width, 250)
                    XCTAssertEqual(editor.formRows.count, 11)
                    for button in descendants(root).compactMap({ $0 as? ActionButton }) {
                        XCTAssertGreaterThanOrEqual(button.bounds.width + 1, button.intrinsicContentSize.width, button.title)
                    }
                } else {
                    let button = try XCTUnwrap(descendants(root).compactMap { $0 as? ConnectionNewButton }.first)
                    XCTAssertGreaterThan(button.bounds.width, 60)
                    XCTAssertEqual(button.segmentCount, 2)
                }
                if let path = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] {
                    let directory = URL(fileURLWithPath: path)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try await Task.sleep(for: .milliseconds(250))
                    let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", directory.appendingPathComponent("\(name)-\(L10n.language.rawValue)-\(theme).png").path]
                    try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
                }
                window.orderOut(nil)
            }
        }
    }
}
