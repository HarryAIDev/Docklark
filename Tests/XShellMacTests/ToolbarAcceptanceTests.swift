import AppKit
import XCTest
import SessionCore
@testable import XShellMac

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
