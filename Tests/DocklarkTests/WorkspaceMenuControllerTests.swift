#if os(macOS)
import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class WorkspaceMenuControllerTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let directory: URL
        let defaultsName = "Docklark.MenuTests." + UUID().uuidString
        let defaults: UserDefaults
        let store: CatalogStore
        let recents: RecentConnectionsStore
        let workspace: SessionWindowController
        var registered: [SessionWindowController]
        var active: NSWindow?
        var menus: WorkspaceMenuController!
        init() throws {
            _ = NSApplication.shared
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defaults = UserDefaults(suiteName: defaultsName)!
            store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
            recents = RecentConnectionsStore(defaults: defaults, persists: false)
            // No SSH process is started and these tests never read/write stored credentials.
            workspace = SessionWindowController(store: store, allowsConnections: false, recents: recents)
            registered = [workspace]; active = workspace.window
            menus = WorkspaceMenuController(appearance: AppearanceSettings(defaults: defaults), store: store,
                windows: { [weak self] in self?.registered ?? [] }, newWindow: {},
                manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
            menus.keyWindow = { [weak self] in self?.active }
        }
        func dispose() {
            registered.forEach { $0.window?.close() }; registered = []; active = nil
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        func item(_ command: WorkspaceMenuCommand, section: WorkspaceMenuSection,
                  scope: WorkspaceMenuScope? = nil) throws -> NSMenuItem {
            let menu = menus.makeMenu(section, scope: scope ?? WorkspaceMenuScope(system: true))
            return try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "Docklark.Command." + command.rawValue })
        }
    }

    func testSystemAndScopedMenusUseTheSameCommands() throws {
        let f = try Fixture(); defer { f.dispose() }
        for section in WorkspaceMenuSection.allCases {
            let system = f.menus.makeMenu(section, scope: WorkspaceMenuScope(system: true))
            let row = f.menus.makeMenu(section, scope: WorkspaceMenuScope(system: false, owner: f.workspace), pullDown: true)
            XCTAssertEqual(system.items.map(\.title), row.items.dropFirst().map(\.title))
            XCTAssertEqual(system.items.map(\.keyEquivalent), row.items.dropFirst().map(\.keyEquivalent))
            XCTAssertEqual(system.items.map(\.keyEquivalentModifierMask), row.items.dropFirst().map(\.keyEquivalentModifierMask))
        }
    }
    func testCheckForUpdatesOpensReleasesWithoutWorkspaceAndStopsWhenQuitting() throws {
        _ = NSApplication.shared
        let oldMainMenu = NSApp.mainMenu, oldServicesMenu = NSApp.servicesMenu
        let oldHelpMenu = NSApp.helpMenu, oldWindowsMenu = NSApp.windowsMenu
        defer {
            NSApp.mainMenu = oldMainMenu; NSApp.servicesMenu = oldServicesMenu
            NSApp.helpMenu = oldHelpMenu; NSApp.windowsMenu = oldWindowsMenu
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        var quitting = false
        var openedURLs: [URL] = []
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(), store: store, windows: { [] },
            newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {},
            isQuitting: { quitting })
        menus.keyWindow = { nil }
        menus.openLink = { openedURLs.append($0) }
        menus.installSystemMenu()
        let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
        appMenu.update()
        let item = try XCTUnwrap(appMenu.item(withTitle: L10n.text("workspace_menu_controller.check_for_updates")))
        XCTAssertEqual(appMenu.index(of: item), appMenu.indexOfItem(withTitle: WorkspaceMenuCommand.about.title) + 1)
        XCTAssertTrue(item.isEnabled)
        XCTAssertEqual(item.keyEquivalent, "")
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://github.com/HarryAIDev/Docklark/releases"])
        quitting = true
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        XCTAssertEqual(openedURLs.count, 1)
    }
    func testDialogFocusNeverFallsBackToAnOldWorkspace() throws {
        let f = try Fixture(); defer { f.dispose() }
        let dialog = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        dialog.isReleasedWhenClosed = false; f.active = dialog
        XCTAssertNil(f.menus.workspace(for: WorkspaceMenuScope(system: true)))
        XCTAssertNil(f.menus.workspace(for: WorkspaceMenuScope(system: false, owner: f.workspace)))
        let item = try f.item(.newTab, section: .tabs)
        XCTAssertFalse(f.menus.validateMenuItem(item))
        let count = f.workspace.layout.tabs.count
        f.menus.performCommand(item)
        XCTAssertEqual(f.workspace.layout.tabs.count, count)
        dialog.close()
    }
    func testInWindowMenuCannotOperateAnotherWorkspace() throws {
        let f = try Fixture(); defer { f.dispose() }
        let second = SessionWindowController(store: f.store, allowsConnections: false, recents: f.recents)
        f.registered.append(second); f.active = second.window
        let scope = WorkspaceMenuScope(system: false, owner: f.workspace)
        XCTAssertNil(f.menus.workspace(for: scope))
        XCTAssertTrue(f.menus.workspace(for: WorkspaceMenuScope(system: true)) === second)
        let item = try f.item(.newTab, section: .tabs, scope: scope)
        f.menus.performCommand(item)
        XCTAssertEqual(second.layout.tabs.count, 1)
        XCTAssertEqual(f.workspace.layout.tabs.count, 1)
    }
    func testClosedOwnerDoesNotRedirectItsMenu() throws {
        let f = try Fixture(); defer { f.dispose() }
        let scope = WorkspaceMenuScope(system: false, owner: f.workspace)
        f.workspace.window?.close(); f.registered = []
        XCTAssertNil(f.menus.workspace(for: scope))
        XCTAssertFalse(f.menus.validateMenuItem(try f.item(.newTab, section: .tabs, scope: scope)))
    }
    func testCompactToolbarIsInstalledOnceWithoutTitlebarMenuAndPreservesFocus() throws {
        let f = try Fixture(); defer { f.dispose() }
        f.menus.installMenuRow(in: f.workspace)
        let first = try XCTUnwrap(f.workspace.commandToolbar)
        f.menus.installMenuRow(in: f.workspace)
        XCTAssertTrue(first === f.workspace.commandToolbar)
        XCTAssertTrue(f.workspace.window!.titlebarAccessoryViewControllers.isEmpty)
        XCTAssertEqual(f.workspace.commandToolbarHost.subviews.count, 1)
        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { child in (child as? NSButton).map { [$0] } ?? buttons(in: child) }
        }
        let controls = buttons(in: first)
        XCTAssertEqual(controls.count, WorkspaceToolbarDefinition.groups.flatMap { $0 }.count + 10)
        XCTAssertNotNil(controls.first { $0.identifier?.rawValue == "Docklark.Toolbar.layout" })
        XCTAssertEqual(controls.filter { $0.identifier?.rawValue == "Docklark.Toolbar.ai" }.count, 1)
        XCTAssertTrue(controls.allSatisfy { !$0.acceptsFirstResponder })
        XCTAssertTrue(controls.allSatisfy { $0.image != nil || $0 is NSPopUpButton })
    }
    func testSessionCommandsAreDisabledOnTheStartPage() throws {
        let f = try Fixture(); defer { f.dispose() }
        for command in [WorkspaceMenuCommand.disconnect, .reconnect, .upload, .fileTransfer] {
            XCTAssertFalse(f.menus.validateMenuItem(try f.item(command, section: .file)))
        }
        XCTAssertTrue(f.menus.validateMenuItem(try f.item(.newTab, section: .tabs)))
        XCTAssertFalse(f.menus.validateMenuItem(try f.item(.splitRight, section: .tabs)))
        XCTAssertFalse(f.menus.validateMenuItem(try f.item(.splitBottom, section: .tabs)))
        XCTAssertFalse(f.menus.validateMenuItem(try f.item(.find, section: .edit)))
    }
    func testFindMenuAndToolbarOpenInlineSearchForTheirOwner() throws {
        let f = try Fixture(); defer { f.dispose() }
        f.workspace.open(ConnectionProfile(name: "Offline", host: "example.invalid", username: "offline"), startImmediately: false)
        f.menus.installMenuRow(in: f.workspace)
        let item = try f.item(.find, section: .edit)
        XCTAssertTrue(f.menus.validateMenuItem(item))
        f.menus.performCommand(item)
        let finder = try XCTUnwrap(f.workspace.searchController)
        XCTAssertEqual(finder.presentation, .inline)
        finder.present(prefill: nil, presentation: .detached)
        f.active = f.workspace.window
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let button = try XCTUnwrap(descendants(f.workspace.commandToolbar!).compactMap { $0 as? NSButton }
            .first { $0.identifier?.rawValue == "Docklark.Toolbar.find" })
        button.performClick(nil)
        XCTAssertEqual(finder.presentation, .inline)
        f.workspace.addHomeTab()
        XCTAssertFalse(f.menus.validateMenuItem(item))
    }
    func testTemporaryRecentConnectionResolvesDespiteNewProfileUUID() throws {
        let f = try Fixture(); defer { f.dispose() }
        let target = try QuickConnectTarget("ssh://menu-test@127.0.0.1:22")
        let profile = try target.profile()
        f.recents.record(profile, catalog: f.store.value)
        let menu = f.menus.makeMenu(.file, scope: WorkspaceMenuScope(system: true))
        let recent = try XCTUnwrap(menu.items.first { $0.title == WorkspaceMenuSubmenu.recents.title }?.submenu)
        let item = try XCTUnwrap(recent.items.first)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(f.workspace.selected?.profile.host, "127.0.0.1")
        XCTAssertEqual(f.workspace.selected?.profile.username, "menu-test")
        XCTAssertFalse(f.workspace.hasRunningSession)
    }
    func testFontChangeIsBoundToTheActiveWorkspaceAndSelectedSession() throws {
        let f = try Fixture(); defer { f.dispose() }
        let profile = try QuickConnectTarget("ssh://menu-test@127.0.0.1:22").profile()
        f.workspace.open(profile, startImmediately: false)
        let first = try XCTUnwrap(f.workspace.selected)
        f.workspace.open(profile, startImmediately: false)
        let second = try XCTUnwrap(f.workspace.selected)
        let item = try f.item(.largerFont, section: .view)
        f.menus.performCommand(item)
        XCTAssertEqual(first.terminal.font.pointSize, 14)
        XCTAssertEqual(second.terminal.font.pointSize, 15)
        f.active = nil; f.menus.performCommand(item)
        XCTAssertEqual(second.terminal.font.pointSize, 15)
        XCTAssertFalse(f.workspace.hasRunningSession)
    }
    func testEditingActionsRetainTheNativeResponderChain() throws {
        let f = try Fixture(); defer { f.dispose() }
        for command in [WorkspaceMenuCommand.undo, .redo, .cut, .copy, .paste] {
            let item = try f.item(command, section: .edit)
            XCTAssertNil(item.target)
            XCTAssertEqual(item.action, NSSelectorFromString(try XCTUnwrap(command.responderAction)))
        }
    }
    func testNativeUndoAndRedoMenuActionsEditOnlyTheFocusedComposer() throws {
        let f = try Fixture(); defer { f.dispose() }
        let editor = f.workspace.commandController.composer
        f.workspace.window?.makeKeyAndOrderFront(nil)
        f.workspace.window?.makeFirstResponder(editor)
        editor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.breakUndoCoalescing()
        let undo = try f.item(.undo, section: .edit), redo = try f.item(.redo, section: .edit)
        XCTAssertTrue(f.workspace.window?.firstResponder === editor)
        XCTAssertNil(undo.target); XCTAssertTrue(editor.validateMenuItem(undo))
        XCTAssertTrue(try XCTUnwrap(f.workspace.window?.firstResponder).tryToPerform(try XCTUnwrap(undo.action), with: undo))
        XCTAssertTrue(editor.string.isEmpty)
        XCTAssertFalse(editor.validateMenuItem(undo)); XCTAssertTrue(editor.validateMenuItem(redo))
        XCTAssertTrue(try XCTUnwrap(f.workspace.window?.firstResponder).tryToPerform(try XCTUnwrap(redo.action), with: redo))
        XCTAssertEqual(editor.string, "中文")
        XCTAssertFalse(f.workspace.hasRunningSession)
    }
    func testCloseHomeTabUsesExistingWorkspaceLifecycle() throws {
        let f = try Fixture(); defer { f.dispose() }
        f.workspace.addHomeTab(); XCTAssertEqual(f.workspace.layout.tabs.count, 2)
        f.menus.performCommand(try f.item(.closeTab, section: .tabs))
        XCTAssertEqual(f.workspace.layout.tabs.count, 1)
        XCTAssertFalse(f.workspace.hasRunningSession)
    }
    func testToolbarCannotDispatchToAnInactiveWorkspace() throws {
        let f = try Fixture(); defer { f.dispose() }
        let scope = WorkspaceMenuScope(system: false, owner: f.workspace)
        let item = f.menus.toolbarItem(.newTab, scope: scope)
        f.active = nil
        XCTAssertFalse(f.menus.toolbarEnabled(item, scope: scope))
        f.menus.performToolbar(item, scope: scope)
        XCTAssertEqual(f.workspace.layout.tabs.count, 1)
        f.active = f.workspace.window; f.menus.performToolbar(item, scope: scope)
        XCTAssertEqual(f.workspace.layout.tabs.count, 2)
    }
    func testSFTPRequiresAuthenticatedGenerationNotJustSavedProfile() throws {
        let f = try Fixture(); defer { f.dispose() }
        let profile = try QuickConnectTarget("ssh://menu-test@127.0.0.1:22").profile()
        f.workspace.open(profile, startImmediately: false)
        let session = try XCTUnwrap(f.workspace.selected)
        XCTAssertNil(session.sftpEndpoint)
        XCTAssertFalse(session.canOpenSFTP)
        XCTAssertFalse(f.menus.validateMenuItem(try f.item(.fileTransfer, section: .file)))
        // Use the lazy initializer; a saved profile is not an authenticated SFTP endpoint.
        let browser = SFTPBrowserWindowController(session: session)
        defer { browser.window?.close() }
        XCTAssertFalse(browser.isAvailable)
        XCTAssertNil(browser.endpoint)
        XCTAssertEqual(browser.generation, session.inputGeneration)
        XCTAssertEqual(browser.window?.title, L10n.text("sftp_browser_window_controller.file_transfer_docklark", "\(session.endpointLabel)"))
        XCTAssertFalse(session.isRunning)
        XCTAssertFalse(f.workspace.hasRunningSession)
    }

}
#endif
