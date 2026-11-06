import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class ToolbarAcceptanceTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func fixture() throws -> (CatalogStore, SessionWindowController, WorkspaceMenuController) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-toolbar-" + UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false))
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(), store: store, windows: { [weak workspace] in workspace.map { [$0] } ?? [] },
            newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        menus.installMenuRow(in: workspace); workspace.showWindow(nil)
        addTeardownBlock { @MainActor in workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        return (store, workspace, menus)
    }
    private func button(_ name: String, in toolbar: WorkspaceToolbarView) throws -> NSButton {
        try XCTUnwrap(descendants(toolbar).first { $0.identifier?.rawValue == "Docklark.Toolbar." + name } as? NSButton)
    }
    func testToolbarShowsAvailableActionsAtFullContrastAndDisablesUnavailableActions() throws {
        let (store, workspace, menus) = try fixture()
        menus.keyWindow = { [weak workspace] in workspace?.window }
        let toolbar = try XCTUnwrap(workspace.commandToolbar)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            workspace.window?.appearance = NSAppearance(named: appearance)
            toolbar.refresh()
            for name in ["tools", "quickSwitch", "workbenchSettings", "connectionSidebar", "inspector", "ai", "layout",
                         "newTab", "terminalColors", "appearance", "monitor", "more", "mode"] {
                let control = try button(name, in: toolbar)
                XCTAssertTrue(control.isEnabled, name)
                XCTAssertTrue(control.isAccessibilityEnabled(), name)
                XCTAssertEqual(control.contentTintColor, .labelColor, name)
            }
            for name in ["filesPanel", "fileTransfer", "find", "disconnect", "keyboard", "recents"] {
                let control = try button(name, in: toolbar)
                XCTAssertFalse(control.isEnabled, name)
                XCTAssertFalse(control.isAccessibilityEnabled(), name)
                XCTAssertNil(control.contentTintColor, name)
            }
        }
        try button("find", in: toolbar).performClick(nil)
        try button("filesPanel", in: toolbar).performClick(nil)
        XCTAssertNil(workspace.searchController)
        XCTAssertFalse(workspace.toolPanels.savedPanelVisibility.files)

        let profile = ConnectionProfile(name: "Offline", host: "example.invalid", username: "demo")
        workspace.open(profile, startImmediately: false)
        for name in ["find", "keyboard"] {
            let control = try button(name, in: toolbar)
            XCTAssertTrue(control.isEnabled, name)
            XCTAssertEqual(control.contentTintColor, .labelColor, name)
        }
        XCTAssertFalse(try button("filesPanel", in: toolbar).isEnabled)
        XCTAssertFalse(try button("reconnect", in: toolbar).isEnabled)
        workspace.recents.record(profile, catalog: store.value)
        XCTAssertTrue(try button("recents", in: toolbar).isEnabled)
        XCTAssertEqual(try button("recents", in: toolbar).contentTintColor, .labelColor)
        try button("find", in: toolbar).performClick(nil)
        XCTAssertEqual(workspace.searchController?.presentation, .inline)
        workspace.addHomeTab()
        XCTAssertFalse(try button("find", in: toolbar).isEnabled)
        XCTAssertFalse(try button("keyboard", in: toolbar).isEnabled)
    }
    func testToolbarEditingButtonsFollowFocusedTerminalValidation() throws {
        let (_, workspace, menus) = try fixture()
        menus.keyWindow = { [weak workspace] in workspace?.window }
        menus.responderTarget = { [weak workspace] _, _ in workspace?.window?.firstResponder }
        workspace.open(ConnectionProfile(name: "Offline", host: "example.invalid", username: "demo"), startImmediately: false)
        let toolbar = try XCTUnwrap(workspace.commandToolbar), terminal = try XCTUnwrap(workspace.selected?.terminal)
        workspace.window?.makeKeyAndOrderFront(nil)
        workspace.focusSelected()
        terminal.feed(text: "sample selection")
        let copy = try button("copy", in: toolbar), paste = try button("paste", in: toolbar)
        toolbar.refresh()
        XCTAssertFalse(copy.isEnabled)
        XCTAssertFalse(paste.isEnabled)
        terminal.selectAll()
        toolbar.refresh()
        XCTAssertTrue(workspace.window?.firstResponder === terminal)
        XCTAssertTrue(copy.isEnabled)
        XCTAssertEqual(copy.contentTintColor, .labelColor)
        terminal.selectNone()
        toolbar.refresh()
        XCTAssertFalse(copy.isEnabled)
    }
    func testFilePanelButtonFollowsSSHLoginAndPanelVisibility() async throws {
        let ssh = try TerminalFixture()
        addTeardownBlock { await ssh.cleanup() }
        let (_, workspace, _) = try fixture()
        var layout = workspace.layout
        layout.insert(ssh.session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(ssh.session))
        let toolbar = try XCTUnwrap(workspace.commandToolbar), files = try button("filesPanel", in: toolbar)
        try await ssh.local()
        XCTAssertFalse(files.isEnabled)
        let port = try ssh.startServer(forceCommand: false, sftp: true)
        let pidFile = ssh.directory.appendingPathComponent("sshd.pid")
        try await ssh.wait { FileManager.default.fileExists(atPath: pidFile.path) }
        ssh.type(ssh.connectCommand(port: port))
        try await ssh.wait { ssh.session.state == .connected && files.isEnabled }
        XCTAssertEqual(files.contentTintColor, .labelColor)
        files.performClick(nil)
        XCTAssertTrue(workspace.toolPanels.filesVisible)
        XCTAssertEqual(files.contentTintColor, .controlAccentColor)
        files.performClick(nil)
        XCTAssertFalse(workspace.toolPanels.filesVisible)
        XCTAssertEqual(files.contentTintColor, .labelColor)
        ssh.session.disconnect()
        try await ssh.wait { !files.isEnabled }
    }
    func testBothToolbarModesUseOnlyIconsAndRetainOnePairOfSplitActions() throws {
        let (_, workspace, menus) = try fixture(); _ = menus
        let old = UserDefaults.standard.object(forKey: "Docklark.CompactToolbar")
        defer {
            if let old { UserDefaults.standard.set(old, forKey: "Docklark.CompactToolbar") } else { UserDefaults.standard.removeObject(forKey: "Docklark.CompactToolbar") }
            NotificationCenter.default.post(name: .init("Docklark.ToolbarModeChanged"), object: nil)
        }
        let toolbar = try XCTUnwrap(workspace.commandToolbar)
        for compact in [false, true] {
            UserDefaults.standard.set(compact, forKey: "Docklark.CompactToolbar")
            NotificationCenter.default.post(name: .init("Docklark.ToolbarModeChanged"), object: nil)
            let controls = descendants(toolbar).compactMap { $0 as? NSButton }
            XCTAssertFalse(controls.contains { ["Docklark.Toolbar.savedWorkspaces", "Docklark.Toolbar.split"].contains($0.identifier?.rawValue ?? "") })
            for control in controls {
                XCTAssertEqual(control.imagePosition, .imageOnly, control.identifier?.rawValue ?? "")
                XCTAssertFalse(control.toolTip?.isEmpty ?? true)
                XCTAssertFalse(control.accessibilityLabel()?.isEmpty ?? true)
                XCTAssertFalse(control.acceptsFirstResponder)
            }
            for id in ["splitRight", "splitBottom"] {
                let matching = controls.filter { $0.identifier?.rawValue == "Docklark.Toolbar." + id }
                XCTAssertEqual(matching.count, 1); XCTAssertFalse(try XCTUnwrap(matching.first).isHidden)
            }
            for id in ["layout", "more", "mode"] {
                let popup = try XCTUnwrap(controls.first { $0.identifier?.rawValue == "Docklark.Toolbar." + id } as? NSPopUpButton)
                XCTAssertEqual(popup.menu?.item(at: 0)?.title, "")
                XCTAssertNotNil(popup.menu?.item(at: 0)?.image, id)
            }
            let find = try XCTUnwrap(controls.first { $0.identifier?.rawValue == "Docklark.Toolbar.find" })
            XCTAssertTrue(find.title.isEmpty); XCTAssertTrue(find.toolTip?.contains("⌘F") == true)
        }
    }
    func testLayoutMenuRefreshesNamedWorkspaceRestoreWithoutAddingToolbarButtons() throws {
        let (store, workspace, menus) = try fixture(); _ = menus
        let toolbar = try XCTUnwrap(workspace.commandToolbar)
        let button = try XCTUnwrap(descendants(toolbar).compactMap { $0 as? NSPopUpButton }.first { $0.identifier?.rawValue == "Docklark.Toolbar.layout" })
        let menu = try XCTUnwrap(button.menu)
        toolbar.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.prefix(3).map(\.title), ["", WorkspacePresentationPreset.terminal.title, WorkspacePresentationPreset.operations.title])
        let snapshot = WorkspaceSnapshot(name: "Acceptance layout", windows: [workspace.snapshot()])
        XCTAssertTrue(WorkspaceSnapshotStore.forCatalog(store).save(snapshot, named: true))
        var restored: [String] = []; workspace.restoreNamedWorkspace = { restored.append($0.name) }
        toolbar.menuNeedsUpdate(menu)
        let savedMenu = try XCTUnwrap(menu.items.last?.submenu)
        let item = try XCTUnwrap(savedMenu.item(withTitle: snapshot.name)), action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        XCTAssertEqual(restored, [snapshot.name]); XCTAssertFalse(workspace.hasRunningSession)
    }
    func testTypingInQuickSwitcherOnlyFiltersUntilExplicitConfirmation() async throws {
        let (store, workspace, menus) = try fixture(); _ = menus
        let profile = ConnectionProfile(name: "AcceptanceSearch", host: "search.example.invalid", username: "demo")
        XCTAssertTrue(store.upsert(profile))
        let homeID = workspace.selectedTabID
        let switcher = WorkspaceQuickSwitcher(workspace: workspace); switcher.present(); defer { switcher.close() }
        let root = try XCTUnwrap(switcher.window?.contentView)
        let search = try XCTUnwrap(descendants(root).compactMap { $0 as? NSSearchField }.first)
        XCTAssertTrue(search.sendsWholeSearchString); XCTAssertFalse(search.sendsSearchStringImmediately)
        XCTAssertNil(search.action); XCTAssertNil(search.target)
        XCTAssertTrue(switcher.window?.makeFirstResponder(search) == true)
        let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
        editor.insertText(profile.name, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(switcher.window?.isVisible == true)
        XCTAssertEqual(workspace.selectedTabID, homeID); XCTAssertTrue(workspace.sessions.isEmpty)
        XCTAssertTrue(switcher.control(search, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(workspace.selected?.profile.id, profile.id); XCTAssertFalse(workspace.hasRunningSession)
    }
    func testRecorderAccessibilityPressFocusesBeforeRecordingAKey() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 250), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 300, height: 26))
        let recorder = KeyRecorder(title: "Record", target: nil, action: nil); recorder.frame = NSRect(x: 20, y: 80, width: 200, height: 28)
        window.contentView?.addSubview(field); window.contentView?.addSubview(recorder); window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(field)); XCTAssertTrue(recorder.accessibilityPerformPress())
        XCTAssertTrue(window.firstResponder === recorder)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
        recorder.keyDown(with: event)
        XCTAssertEqual(recorder.recorded?.0, 40); XCTAssertEqual(recorder.recorded?.1, ["control", "option"])
        XCTAssertTrue(field.stringValue.isEmpty)
    }
    func testSettingsEmptyLogsAndSavedConnectionContextAreSpecific() throws {
        let (store, workspace, menus) = try fixture(); _ = (workspace, menus)
        let profile = ConnectionProfile(name: "Saved source", host: "saved.example.invalid", username: "operator")
        XCTAssertTrue(store.upsert(profile))
        let settings = WorkbenchSettingsController(catalog: store); settings.showWindow(nil); defer { settings.close() }
        let root = try XCTUnwrap(settings.window?.contentView), views = descendants(root)
        let pages = try XCTUnwrap(views.compactMap { $0 as? NSSegmentedControl }.first)
        pages.selectedSegment = 3; XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pages.action), to: pages.target, from: pages))
        let preview = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { !$0.isEditable })
        XCTAssertTrue(preview.string.contains(toolText("暂无会话日志", "No transcripts")))
        pages.selectedSegment = 4; XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pages.action), to: pages.target, from: pages))
        XCTAssertTrue(descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("operator@saved.example.invalid:22") && $0.stringValue.contains(toolText("已保存连接", "Saved connection")) })
        let picker = try XCTUnwrap(descendants(root).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == toolText("操作所属会话", "Target session") })
        XCTAssertTrue(picker.isHidden)
    }
}
