import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class WorkspaceShortcutTests: XCTestCase {
    private func workspace(store: CatalogStore? = nil, preferences: WorkspaceViewPreferences? = nil) throws -> SessionWindowController {
        _ = NSApplication.shared
        let name = "Docklark.Shortcuts." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let workspace = SessionWindowController(store: store ?? CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            viewPreferences: preferences ?? WorkspaceViewPreferences(defaults: defaults))
        addTeardownBlock { @MainActor in
            workspace.window?.close(); defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        workspace.showWindow(nil); workspace.window?.setContentSize(NSSize(width: 1000, height: 720))
        workspace.window?.makeKeyAndOrderFront(nil); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        return workspace
    }
    private func settle(_ workspace: SessionWindowController) async throws {
        workspace.window?.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(80))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func buttons(_ bar: HorizontalBar) -> [ActionButton] {
        bar.row.arrangedSubviews.compactMap { $0 as? ActionButton }.filter { $0.shortcutID != nil }
    }
    private func point(_ view: NSView, x: CGFloat? = nil, y: CGFloat? = nil) throws -> NSPoint {
        try XCTUnwrap(view.window).convertPoint(toScreen: view.convert(NSPoint(x: x ?? view.bounds.midX, y: y ?? view.bounds.midY), to: nil))
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func seed(_ workspace: SessionWindowController, count: Int = 4) {
        XCTAssertTrue(workspace.store.modify { catalog in
            catalog.connections = (0..<count).map { ConnectionProfile(name: "服务器 \($0)", host: "example.invalid", username: "tester") }
            catalog.commands = (0..<count).map { QuickCommand(name: "命令 \($0)", group: $0.isMultiple(of: 2) ? "A" : "B", text: "echo \($0)", mode: .execute) }
        })
    }
    private func capture(_ workspace: SessionWindowController, _ name: String) throws {
        guard let evidence = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let window = workspace.window else { return }
        let directory = URL(fileURLWithPath: evidence)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        window.contentView?.displayIfNeeded()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory.appendingPathComponent(name + ".png").path]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }

    func testFourEdgesSynchronizePreserveTerminalAndKeepOneBottomComposer() async throws {
        let first = try workspace(); seed(first, count: 24)
        first.open(first.store.value.connections[0], startImmediately: false)
        let terminal = try XCTUnwrap(first.selected), generation = terminal.inputGeneration
        let second = try workspace(store: first.store, preferences: first.viewPreferences)
        for edge in WorkspaceBarEdge.allCases {
            var layout = WorkspaceBarLayout()
            layout.move(.favorites, to: edge, at: 0); layout.move(.quickCommands, to: edge, at: 1)
            first.viewPreferences.setBarLayout(layout)
            for workspace in [first, second] {
                try await settle(workspace)
                let dock = try XCTUnwrap(workspace.shortcutDock), favorite = try XCTUnwrap(dock.bars[.favorites]), commands = try XCTUnwrap(dock.bars[.quickCommands])
                XCTAssertEqual(workspace.viewPreferences.barLayout, layout)
                XCTAssertEqual(favorite.isVertical, edge.isVertical); XCTAssertEqual(commands.isVertical, edge.isVertical)
                let a = favorite.convert(favorite.bounds, to: dock), b = commands.convert(commands.bounds, to: dock)
                XCTAssertGreaterThanOrEqual(a.minY, b.maxY - 1)
                if edge.isVertical {
                    XCTAssertEqual(favorite.bounds.width, 180, accuracy: 1); XCTAssertEqual(commands.bounds.width, 180, accuracy: 1)
                    XCTAssertEqual(a.height, b.height, accuracy: 1)
                }
                let composer = workspace.commandController.view.convert(workspace.commandController.view.bounds, to: dock)
                XCTAssertEqual(composer.minY, dock.bounds.minY, accuracy: 1)
                XCTAssertEqual(descendants(dock).compactMap { $0 as? CommandComposerView }.count, 1)
                let list = workspace.commandController.quickBar
                XCTAssertGreaterThan(list.bounds.width, 50); XCTAssertGreaterThan(list.bounds.height, 20)
                XCTAssertFalse(list.hasAmbiguousLayout)
            }
            XCTAssertTrue(first.selected === terminal); XCTAssertEqual(terminal.inputGeneration, generation)
            first.window?.makeKeyAndOrderFront(nil)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                first.window?.appearance = NSAppearance(named: appearance); try await settle(first)
                try capture(first, "dock-\(edge.rawValue)-\(appearance == .aqua ? "light" : "dark")")
            }
        }
        first.viewPreferences.setVisible(.favorites, false); try await settle(first)
        XCTAssertTrue(first.favoritesDockBar.isHidden)
        first.viewPreferences.restoreDefaults(); try await settle(first)
        XCTAssertEqual(first.viewPreferences.barLayout, WorkspaceBarLayout())
        XCTAssertFalse(first.favoritesDockBar.isVertical); XCTAssertFalse(first.favoritesDockBar.isHidden)
    }
    func testPreferencesReloadAndMalformedLayoutFallsBack() throws {
        let suite = "Docklark.DockPreferences." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = WorkspaceViewPreferences(defaults: defaults)
        var layout = WorkspaceBarLayout(); layout.move(.quickCommands, to: .left, at: 0)
        preferences.setBarLayout(layout)
        XCTAssertEqual(WorkspaceViewPreferences(defaults: defaults).barLayout, layout)
        layout.left.append(.favorites)
        defaults.set(try JSONEncoder().encode(layout), forKey: "Docklark.BarLayout")
        XCTAssertEqual(preferences.barLayout, WorkspaceBarLayout())
        defaults.set(Data("invalid".utf8), forKey: "Docklark.BarLayout")
        XCTAssertEqual(preferences.barLayout, WorkspaceBarLayout())
    }
    func testFavoriteAndCommandReorderPersistRefreshWindowsAndCancelOutside() async throws {
        let first = try workspace(); seed(first)
        let second = try workspace(store: first.store)
        first.window?.makeKeyAndOrderFront(nil); try await settle(first)
        let oldConnections = first.store.value.connections, ids = oldConnections.map(\.id)
        let drag = WorkspaceShortcutDrag(workspace: first, payload: .favorite(ids[0]))
        drag.update(at: try point(first.favoriteBar, x: first.favoriteBar.bounds.width - 24))
        XCTAssertTrue(drag.finish())
        XCTAssertEqual(first.store.value.orderedFavorites.map(\.id), [ids[1], ids[2], ids[3], ids[0]])
        XCTAssertEqual(first.store.value.connections, oldConnections)
        XCTAssertEqual(buttons(second.favoriteBar).compactMap(\.shortcutID), first.store.value.orderedFavorites.map(\.id))
        XCTAssertEqual(try first.store.file.load().favoriteOrder, first.store.value.favoriteOrder)
        let commands = first.store.value.commands
        try await settle(first)
        let commandDrag = WorkspaceShortcutDrag(workspace: first, payload: .command(commands[3], group: nil))
        commandDrag.update(at: try point(try XCTUnwrap(buttons(first.commandController.quickBar).first), x: 1))
        XCTAssertTrue(commandDrag.finish())
        XCTAssertEqual(first.store.value.commands.map(\.id), [commands[3].id] + commands.prefix(3).map(\.id))
        let snapshot = first.store.value
        let cancel = WorkspaceShortcutDrag(workspace: first, payload: .favorite(ids[1]))
        cancel.update(at: NSPoint(x: -50000, y: -50000)); XCTAssertFalse(cancel.finish())
        XCTAssertEqual(first.store.value, snapshot); XCTAssertTrue(first.sessions.isEmpty)
    }
    func testGroupFilteredDragOnlyReordersItsSlots() async throws {
        let workspace = try workspace(); seed(workspace, count: 6)
        let picker = try XCTUnwrap(descendants(workspace.commandController.quickCommandsBar).compactMap { $0 as? NSPopUpButton }.first)
        picker.select(try XCTUnwrap(picker.itemArray.first { $0.representedObject as? String == "A" }))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(picker.action), to: picker.target, from: picker)); try await settle(workspace)
        let old = workspace.store.value.commands
        let drag = WorkspaceShortcutDrag(workspace: workspace, payload: .command(old[4], group: "A"))
        drag.update(at: try point(try XCTUnwrap(buttons(workspace.commandController.quickBar).first), x: 1))
        XCTAssertTrue(drag.finish())
        XCTAssertEqual(workspace.store.value.commands, [old[4], old[1], old[0], old[3], old[2], old[5]])
    }
    func testFailedSaveAndStaleDragLeaveCatalogUnchanged() async throws {
        let workspace = try workspace(); seed(workspace); try await settle(workspace)
        let old = workspace.store.value, ids = old.orderedFavorites.map(\.id)
        var errors = 0; workspace.store.reportError = { _, _ in errors += 1 }
        let drag = WorkspaceShortcutDrag(workspace: workspace, payload: .favorite(ids[0]))
        drag.update(at: try point(workspace.favoriteBar, x: workspace.favoriteBar.bounds.width - 24))
        try FileManager.default.removeItem(at: workspace.store.file.url)
        try FileManager.default.createDirectory(at: workspace.store.file.url, withIntermediateDirectories: false)
        XCTAssertFalse(drag.finish()); XCTAssertEqual(errors, 1); XCTAssertEqual(workspace.store.value, old)
        try FileManager.default.removeItem(at: workspace.store.file.url)
        try workspace.store.file.save(old)
        let stale = WorkspaceShortcutDrag(workspace: workspace, payload: .favorite(ids[0]))
        stale.update(at: try point(workspace.favoriteBar, x: workspace.favoriteBar.bounds.width - 24))
        XCTAssertTrue(workspace.store.modify { $0.connections[0].favorite = false })
        let current = workspace.store.value
        XCTAssertFalse(stale.finish()); XCTAssertEqual(workspace.store.value, current)
    }
    func testMouseTrackingKeepsClickAndCancelsExecutionForDragAndEscape() async throws {
        let workspace = try workspace(); seed(workspace); try await settle(workspace)
        let button = try XCTUnwrap(buttons(workspace.favoriteBar).first), window = try XCTUnwrap(workspace.window)
        let origin = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        var clicks = 0; button.handler = { clicks += 1 }
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp, origin), atStart: true)
        button.mouseDown(with: try event(.leftMouseDown, origin)); XCTAssertEqual(clicks, 1)
        let outside = NSPoint(x: origin.x, y: origin.y - 150)
        NSApp.postEvent(try event(.leftMouseUp, outside), atStart: true)
        NSApp.postEvent(try event(.leftMouseDragged, outside), atStart: true)
        button.mouseDown(with: try event(.leftMouseDown, origin)); XCTAssertEqual(clicks, 1)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: origin, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        NSApp.postEvent(escape, atStart: true)
        NSApp.postEvent(try event(.leftMouseDragged, outside), atStart: true)
        button.mouseDown(with: try event(.leftMouseDown, origin)); XCTAssertEqual(clicks, 1)
        XCTAssertTrue(workspace.sessions.isEmpty)
    }
    func testSideDockMinimumSizeVerticalOrderAndAutoScrolling() async throws {
        let workspace = try workspace(); seed(workspace, count: 50)
        workspace.open(workspace.store.value.connections[0], startImmediately: false)
        var layout = WorkspaceBarLayout(); layout.move(.quickCommands, to: .left, at: 0); layout.move(.favorites, to: .right, at: 0)
        workspace.viewPreferences.setBarLayout(layout)
        workspace.window?.setContentSize(NSSize(width: 900, height: 650)); try await settle(workspace)
        let bar = workspace.commandController.quickBar, items = buttons(bar)
        XCTAssertTrue(bar.isVertical); XCTAssertGreaterThan(bar.row.bounds.height, bar.bounds.height)
        for i in 1..<items.count { XCTAssertGreaterThan(items[i].frame.minY, items[i - 1].frame.minY) }
        XCTAssertEqual(bar.contentView.bounds.minY, 0, accuracy: 1)
        let command = workspace.store.value.commands[0]
        let drag = WorkspaceShortcutDrag(workspace: workspace, payload: .command(command, group: nil))
        let position = try point(bar, y: bar.isFlipped ? bar.bounds.maxY - 3 : 3)
        for _ in 0..<6 { drag.update(at: position); try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(bar.contentView.bounds.minY, 0)
        XCTAssertFalse(drag.finish(cancelled: true))
        workspace.window?.setContentSize(try XCTUnwrap(workspace.window).contentMinSize); try await settle(workspace)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(workspace.selected).terminal.terminalDimensions.cols, 15)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(workspace.selected).terminal.terminalDimensions.rows, 2)
        XCTAssertGreaterThan(workspace.commandController.composer.visibleRect.width, 0)
        try capture(workspace, "dock-minimum")
    }

    func testHandleGestureDocksAndSameSideDropChangesOrder() async throws {
        let workspace = try workspace(); seed(workspace); try await settle(workspace)
        let handle = workspace.favoritesDockBar.handle, window = try XCTUnwrap(workspace.window)
        let origin = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let dock = try XCTUnwrap(workspace.shortcutDock)
        let target = dock.convert(NSPoint(x: 3, y: dock.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType, _ location: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp, target), atStart: true)
        NSApp.postEvent(try event(.leftMouseDragged, target), atStart: true)
        handle.mouseDown(with: try event(.leftMouseDown, origin))
        XCTAssertEqual(workspace.viewPreferences.barLayout.left, [.favorites])
        var layout = workspace.viewPreferences.barLayout; layout.move(.quickCommands, to: .left, at: 1)
        workspace.viewPreferences.setBarLayout(layout); try await settle(workspace)
        let commandBar = workspace.commandController.quickCommandsBar!
        let drag = WorkspaceShortcutDrag(workspace: workspace, payload: .bar(.favorites))
        drag.update(at: try point(commandBar, y: commandBar.bounds.minY + 10))
        XCTAssertTrue(drag.finish()); XCTAssertEqual(workspace.viewPreferences.barLayout.left, [.quickCommands, .favorites])
        XCTAssertTrue(workspace.sessions.isEmpty)
    }
    func testHorizontalDragAutoScrollDoesNotChangeOrderUntilDrop() async throws {
        let workspace = try workspace(); seed(workspace, count: 80); try await settle(workspace)
        let bar = workspace.commandController.quickBar, old = workspace.store.value.commands
        let drag = WorkspaceShortcutDrag(workspace: workspace, payload: .command(old[0], group: nil))
        let edge = try point(bar, x: bar.bounds.maxX - 3)
        for _ in 0..<6 { drag.update(at: edge); try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(bar.contentView.bounds.minX, 0); XCTAssertEqual(workspace.store.value.commands, old)
        XCTAssertFalse(drag.finish(cancelled: true)); XCTAssertEqual(workspace.store.value.commands, old)
    }
}
