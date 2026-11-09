import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class ConnectionSidebarTests: XCTestCase {
    private func fixture(store: CatalogStore? = nil) throws -> SessionWindowController {
        _ = NSApplication.shared
        let name = "Docklark.SidebarTests." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let store = store ?? CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            colors: TerminalColorSettings(defaults: defaults), opacity: WindowOpacitySettings(defaults: defaults),
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(defaults: defaults), store: store,
            windows: { [weak workspace] in workspace.map { [$0] } ?? [] }, newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        workspace.installCommandToolbar(menus: menus); workspace.showWindow(nil)
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in
            workspace.sessions.forEach { $0.close() }
            for _ in 0..<150 where workspace.hasRunningSession { try? await Task.sleep(for: .milliseconds(20)) }
            workspace.window?.close(); defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        return workspace
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func control<T: NSView>(_ suffix: String, in workspace: SessionWindowController, as type: T.Type = T.self) throws -> T {
        let root = try XCTUnwrap(workspace.window?.contentView)
        return try XCTUnwrap(descendants(root).first { $0.identifier?.rawValue == "Docklark.ConnectionSidebar." + suffix } as? T)
    }
    private func show(_ workspace: SessionWindowController) throws -> ConnectionSidebarOutline {
        if !workspace.toolPanels.connectionSidebarVisible { workspace.toolPanels.toggleConnectionSidebar() }
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        return try control("Tree", in: workspace)
    }
    private func node(_ id: ConnectionSidebarItem.ID, in outline: NSOutlineView) throws -> ConnectionSidebarNode {
        func find(_ node: ConnectionSidebarNode) -> ConnectionSidebarNode? {
            if node.item.id == id { return node }
            return node.children.lazy.compactMap(find).first
        }
        return try XCTUnwrap((0..<outline.numberOfRows).lazy.compactMap { (outline.item(atRow: $0) as? ConnectionSidebarNode).flatMap(find) }.first)
    }
    private func select(_ id: ConnectionSidebarItem.ID, in outline: NSOutlineView) throws {
        outline.expandItem(nil, expandChildren: true)
        let row = outline.row(forItem: try node(id, in: outline)); XCTAssertGreaterThanOrEqual(row, 0)
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }
    private func search(_ value: String, in workspace: SessionWindowController) throws {
        let field: NSSearchField = try control("Search", in: workspace)
        field.stringValue = value
        let outline: ConnectionSidebarOutline = try control("Tree", in: workspace)
        try XCTUnwrap(outline.delegate as? WorkspaceConnectionSidebar).controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    private func value(_ key: String, in workspace: SessionWindowController) throws -> String {
        let field: NSTextField = try control("Detail." + key, in: workspace); return field.stringValue
    }
    private func settle(_ workspace: SessionWindowController) async throws {
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func profile(_ name: String = "同名连接", host: String = "first.example.invalid", folder: String = "正式/数据库", favorite: Bool = true) -> ConnectionProfile {
        ConnectionProfile(name: name, host: host, port: 2222, username: "operator", group: folder, favorite: favorite, notes: "第一行说明\n第二行说明")
    }

    func testToolbarTintTracksToggleRestoreAndResponsiveVisibility() async throws {
        let workspace = try fixture(), root = try XCTUnwrap(workspace.window?.contentView)
        let button = try XCTUnwrap(descendants(root).first { $0.identifier?.rawValue == "Docklark.Toolbar.connectionSidebar" } as? NSButton)
        XCTAssertFalse(workspace.toolPanels.connectionSidebarVisible); XCTAssertEqual(button.contentTintColor, .labelColor)
        button.performClick(nil); try await settle(workspace)
        XCTAssertTrue(workspace.toolPanels.connectionSidebarVisible); XCTAssertEqual(button.contentTintColor, .controlAccentColor)
        XCTAssertEqual(button.accessibilityValue() as? String, toolText("已展开", "Expanded"))
        button.performClick(nil); XCTAssertFalse(workspace.toolPanels.connectionSidebarVisible); XCTAssertEqual(button.contentTintColor, .labelColor)
        workspace.toolPanels.restorePanelVisibility(sidebar: true, resources: false, files: false)
        XCTAssertTrue(workspace.toolPanels.connectionSidebarVisible); XCTAssertEqual(button.contentTintColor, .controlAccentColor)
        workspace.window?.setContentSize(NSSize(width: 330, height: 550)); try await settle(workspace)
        XCTAssertFalse(workspace.toolPanels.connectionSidebarVisible); XCTAssertTrue(workspace.toolPanels.savedPanelVisibility.sidebar)
        XCTAssertEqual(button.contentTintColor, .labelColor)
        workspace.window?.setContentSize(NSSize(width: 1200, height: 760)); try await settle(workspace)
        XCTAssertTrue(workspace.toolPanels.connectionSidebarVisible); XCTAssertEqual(button.contentTintColor, .controlAccentColor)
    }

    func testTreeIsSingleLineAndSelectionShowsSixReadOnlyValuesWithoutConnecting() throws {
        let workspace = try fixture(), first = profile(), second = profile(host: "second.example.invalid")
        XCTAssertTrue(workspace.store.upsert(first)); XCTAssertTrue(workspace.store.upsert(second))
        XCTAssertTrue(workspace.store.modify { try $0.addConnectionFolder("空目录"); try $0.setConnectionFolderColor(0x64B5F6, for: "正式") })
        let outline = try show(workspace)
        XCTAssertEqual(outline.rowHeight, 22)
        XCTAssertTrue(outline.isItemExpanded(try node(.allConnections, in: outline)))
        XCTAssertTrue(outline.isItemExpanded(try node(.folder("正式"), in: outline)))
        XCTAssertFalse(outline.isItemExpanded(try node(.folder("正式/数据库"), in: outline)))
        XCTAssertTrue(try node(.folder("空目录"), in: outline).children.isEmpty)
        try select(.connection(second.id), in: outline)
        XCTAssertEqual(try value("Name", in: workspace), second.name)
        XCTAssertEqual(try value("Host", in: workspace), second.host)
        XCTAssertEqual(try value("User", in: workspace), second.username)
        XCTAssertEqual(try value("Protocol", in: workspace), "SSH")
        XCTAssertEqual(try value("Port", in: workspace), "2222")
        XCTAssertEqual(try value("Notes", in: workspace), second.notes)
        XCTAssertTrue(workspace.sessions.isEmpty)
        let item = try node(.connection(second.id), in: outline)
        XCTAssertEqual(item.item.color, 0x64B5F6)
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: outline.row(forItem: item), makeIfNecessary: true) as? NSTableCellView)
        XCTAssertEqual(cell.textField?.maximumNumberOfLines, 1); XCTAssertEqual(cell.textField?.stringValue, second.name)
        let field: NSTextField = try control("Detail.Host", in: workspace)
        XCTAssertFalse(field.isEditable); XCTAssertTrue(field.isSelectable)
        try select(.folder("空目录"), in: outline)
        XCTAssertEqual(try value("Host", in: workspace), "")
        XCTAssertFalse(try control("Open", in: workspace, as: NSButton.self).isEnabled)
        XCTAssertFalse(try control("Properties", in: workspace, as: NSButton.self).isEnabled)
    }

    func testSearchKeepsAncestorsRestoresExpansionAndIncludesAllSavedConnections() throws {
        let workspace = try fixture(), favorite = profile(), other = profile("备用", host: "other.invalid", folder: "测试", favorite: false)
        XCTAssertTrue(workspace.store.upsert(favorite)); XCTAssertTrue(workspace.store.upsert(other))
        workspace.open(other, startImmediately: false)
        let sessionID = try XCTUnwrap(workspace.selected?.id), outline = try show(workspace)
        outline.collapseItem(try node(.folder("正式"), in: outline), collapseChildren: true)
        try search(favorite.host, in: workspace)
        XCTAssertTrue(outline.isItemExpanded(try node(.folder("正式"), in: outline)))
        XCTAssertGreaterThanOrEqual(outline.row(forItem: try node(.connection(favorite.id), in: outline)), 0)
        try select(.connection(favorite.id), in: outline)
        try search("", in: workspace)
        XCTAssertFalse(outline.isItemExpanded(try node(.folder("正式"), in: outline)))
        XCTAssertEqual(outline.selectedRow, -1)
        XCTAssertNoThrow(try node(.connection(favorite.id), in: outline))
        XCTAssertNoThrow(try node(.connection(other.id), in: outline))
        XCTAssertEqual(try node(.openSessions, in: outline).children.map(\.item.id), [.session(sessionID)])
        try select(.connection(favorite.id), in: outline); try search("no-such-result", in: workspace)
        XCTAssertEqual(outline.numberOfRows, 2); XCTAssertEqual(outline.selectedRow, -1)
        XCTAssertEqual(try value("Host", in: workspace), "")
        XCTAssertEqual(workspace.sessions.count, 1)
        let field: NSSearchField = try control("Search", in: workspace)
        XCTAssertNil(field.action); XCTAssertNil(field.target)
        let surface = try XCTUnwrap(field.superview as? ConnectionSidebarSurface)
        XCTAssertEqual(field.frame.minX, 8, accuracy: 0.5)
        XCTAssertEqual(field.frame.maxX, surface.bounds.maxX - 8, accuracy: 0.5)
        XCTAssertFalse(descendants(surface).contains { $0.identifier?.rawValue == "Docklark.ConnectionSidebar.Favorites" })
    }

    func testCatalogEditMoveAndRemovalKeepIdentityAndClearStaleDetails() throws {
        let workspace = try fixture(); var original = profile()
        XCTAssertTrue(workspace.store.upsert(original))
        let outline = try show(workspace); try select(.connection(original.id), in: outline)
        original.name = "重命名"; original.host = "changed.invalid"; original.group = "新目录/子目录"
        XCTAssertTrue(workspace.store.upsert(original))
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ConnectionSidebarNode)?.item.id, .connection(original.id))
        XCTAssertEqual(try value("Host", in: workspace), "changed.invalid")
        XCTAssertTrue(outline.isItemExpanded(try node(.folder("新目录/子目录"), in: outline)))
        XCTAssertTrue(workspace.store.modify { $0.connections.removeAll() })
        XCTAssertEqual(outline.selectedRow, -1); XCTAssertEqual(try value("Name", in: workspace), "")
    }

    func testPropertiesUsesSelectedIDAndSaveRefreshesDetails() async throws {
        let workspace = try fixture(), first = profile(), second = profile(host: "second.invalid")
        XCTAssertTrue(workspace.store.upsert(first)); XCTAssertTrue(workspace.store.upsert(second))
        let outline = try show(workspace); try select(.connection(second.id), in: outline)
        var edited: UUID?
        workspace.connectionActions.presentEditor = { value, requiresPassword in
            XCTAssertFalse(requiresPassword); edited = value.id
            var next = value; next.notes = "更新的说明"
            return ConnectionEdit(profile: next, password: nil)
        }
        try control("Properties", in: workspace, as: NSButton.self).performClick(nil)
        try await settle(workspace)
        XCTAssertEqual(edited, second.id); XCTAssertEqual(try value("Notes", in: workspace), "更新的说明")
        XCTAssertTrue(workspace.sessions.isEmpty)
        try control("Open", in: workspace, as: NSButton.self).performClick(nil)
        XCTAssertEqual(workspace.selected?.profile.id, second.id); XCTAssertFalse(workspace.hasRunningSession)
        workspace.open(profile("临时", folder: "默认"), startImmediately: false); try await settle(workspace)
        try select(.session(try XCTUnwrap(workspace.selected?.id)), in: outline)
        XCTAssertFalse(try control("Properties", in: workspace, as: NSButton.self).isEnabled)
    }

    func testSessionRenameMoveAndCloseResolveCurrentOwnerWithoutOpeningAnotherSession() async throws {
        let first = try fixture(), second = try fixture(store: first.store), profile = profile()
        XCTAssertTrue(first.store.upsert(profile)); first.open(profile, startImmediately: false)
        let session = try XCTUnwrap(first.selected), outline = try show(first)
        try select(.session(session.id), in: outline)
        session.displayName = "会话别名"; try await settle(first)
        XCTAssertEqual(try value("Name", in: first), "会话别名")
        XCTAssertTrue(SessionMoveCoordinator.shared.move(session.id, from: first, to: second, pane: second.layout.activePane))
        // Invoke before the queued outline refresh: the action must resolve the live owner by ID.
        try control("Open", in: first, as: NSButton.self).performClick(nil)
        XCTAssertEqual(second.selected?.id, session.id); XCTAssertTrue(first.sessions.isEmpty); XCTAssertEqual(second.sessions.count, 1)
        try await settle(first)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? ConnectionSidebarNode)?.item.id, .session(session.id))
        second.closeTab(session.id, confirmRunning: false); try await settle(first)
        XCTAssertTrue(try node(.openSessions, in: outline).children.isEmpty)
        XCTAssertEqual(try value("Host", in: first), "")
        XCTAssertFalse(try control("Open", in: first, as: NSButton.self).isEnabled)
    }

    func testReturnOpensOnlyExplicitlySelectedSavedConnection() throws {
        let workspace = try fixture(), profile = profile()
        XCTAssertTrue(workspace.store.upsert(profile)); let outline = try show(workspace)
        try select(.connection(profile.id), in: outline)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: try XCTUnwrap(workspace.window).windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        outline.keyDown(with: event)
        XCTAssertEqual(workspace.selected?.profile.id, profile.id); XCTAssertFalse(workspace.hasRunningSession)
    }

    func testSearchCompositionAndTypingDoNotConnectUntilExplicitReturn() async throws {
        let workspace = try fixture(), profile = profile()
        XCTAssertTrue(workspace.store.upsert(profile)); let outline = try show(workspace)
        try select(.connection(profile.id), in: outline)
        let field: NSSearchField = try control("Search", in: workspace)
        XCTAssertTrue(workspace.window?.makeFirstResponder(field) == true)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(profile.name, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(workspace.sessions.isEmpty)
        let sidebar = try XCTUnwrap(outline.delegate as? WorkspaceConnectionSidebar)
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertFalse(sidebar.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(workspace.sessions.isEmpty)
        editor.unmarkText(); try search(profile.name, in: workspace); try select(.connection(profile.id), in: outline)
        XCTAssertTrue(sidebar.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(workspace.selected?.profile.id, profile.id); XCTAssertFalse(workspace.hasRunningSession)
    }

    func testLocalAndManualSSHDetailsUseRuntimeTargetWithoutEditingSavedProfile() async throws {
        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }
        var catalog = Catalog(); catalog.connections = [fixture.session.profile]
        try await fixture.local()
        let local = ConnectionSidebarItem.session(fixture.session, catalog: catalog)
        XCTAssertEqual(local.values[1], toolText("本地", "Local")); XCTAssertEqual(local.values[4], "—")
        let port = try fixture.startServer(); try await Task.sleep(for: .milliseconds(150))
        fixture.type(fixture.connectCommand(port: port)); try await fixture.wait { fixture.session.state == .connected }
        let remote = ConnectionSidebarItem.session(fixture.session, catalog: catalog)
        XCTAssertEqual(remote.values[1], "127.0.0.1"); XCTAssertEqual(remote.values[2], NSUserName()); XCTAssertEqual(remote.values[4], String(port))
        XCTAssertNil(remote.profileID)
    }

    func testLongDetailsAndCompactLayoutInBothAppearances() async throws {
        let workspace = try fixture(); var long = profile(String(repeating: "很长的连接名称", count: 8))
        long.notes = (1...30).map { "说明第 \($0) 行：支持换行、复制以及独立滚动。" }.joined(separator: "\n")
        XCTAssertTrue(workspace.store.upsert(long))
        for index in 1...14 { XCTAssertTrue(workspace.store.upsert(profile("服务器 \(index)", host: "server-\(index).invalid", folder: "正式"))) }
        workspace.open(long, startImmediately: false)
        let outline = try show(workspace); try select(.connection(long.id), in: outline)
        let window = try XCTUnwrap(workspace.window), originalMinimum = window.contentMinSize
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            for size in [NSSize(width: 1200, height: 760), NSSize(width: 760, height: 420)] {
                window.setContentSize(size); try await settle(workspace)
                let details: NSScrollView = try control("Details", in: workspace)
                XCTAssertLessThanOrEqual(details.frame.height, 160)
                XCTAssertGreaterThan(try XCTUnwrap(details.documentView).bounds.height, details.contentView.bounds.height)
                XCTAssertGreaterThan(outline.enclosingScrollView?.frame.height ?? 0, 20)
                XCTAssertEqual(window.contentMinSize, originalMinimum)
                let cell = try XCTUnwrap(outline.view(atColumn: 0, row: outline.row(forItem: try node(.connection(long.id), in: outline)), makeIfNecessary: true) as? NSTableCellView)
                XCTAssertEqual(cell.textField?.maximumNumberOfLines, 1); XCTAssertTrue(cell.toolTip?.contains(long.name) == true)
                try capture(workspace, name: "sidebar-\(L10n.language.rawValue)-\(appearance == .aqua ? "light" : "dark")-\(Int(size.width))")
            }
        }
    }
    func testContextMenuSelectsClickedConnectionAndKeepsItsIDWhenSelectionChanges() throws {
        let workspace = try fixture(), first = profile(), second = profile(host: "second.invalid")
        XCTAssertTrue(workspace.store.upsert(first)); XCTAssertTrue(workspace.store.upsert(second))
        let outline = try show(workspace); try select(.connection(first.id), in: outline)
        let sidebar = try XCTUnwrap(outline.delegate as? WorkspaceConnectionSidebar)
        let menu = sidebar.makeContextMenu(row: outline.row(forItem: try node(.connection(second.id), in: outline)))
        XCTAssertEqual(try value("Host", in: workspace), second.host)
        try select(.connection(first.id), in: outline)
        let connect = try XCTUnwrap(menu.item(withTitle: L10n.text("common.connect")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(connect.action), to: connect.target, from: connect))
        XCTAssertEqual(workspace.selected?.profile.id, second.id)
        let empty = sidebar.makeContextMenu(row: -1)
        XCTAssertEqual(outline.selectedRow, -1); XCTAssertEqual(empty.items.count, 1)
        XCTAssertNil(empty.item(withTitle: L10n.text("common.connect")))
    }

    func testSessionContextMenuResolvesMovedOwnerAndRejectsRemovedSession() async throws {
        let first = try fixture(), second = try fixture(store: first.store)
        first.open(profile(), startImmediately: false)
        let session = try XCTUnwrap(first.selected), outline = try show(first)
        try select(.session(session.id), in: outline)
        let sidebar = try XCTUnwrap(outline.delegate as? WorkspaceConnectionSidebar)
        let menu = sidebar.makeContextMenu(row: outline.selectedRow)
        XCTAssertNil(menu.item(withTitle: toolText("连接属性…", "Connection properties…")))
        XCTAssertTrue(SessionMoveCoordinator.shared.move(session.id, from: first, to: second, pane: second.layout.activePane))
        let reveal = try XCTUnwrap(menu.item(withTitle: toolText("定位会话", "Reveal session")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(reveal.action), to: reveal.target, from: reveal))
        XCTAssertEqual(second.selected?.id, session.id)
        let close = try XCTUnwrap(menu.item(withTitle: L10n.text("workspace.close_current")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(close.action), to: close.target, from: close)); try await settle(first)
        XCTAssertTrue(second.sessions.isEmpty)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(reveal.action), to: reveal.target, from: reveal))
        XCTAssertTrue(first.sessions.isEmpty); XCTAssertTrue(second.sessions.isEmpty)
    }

    private func capture(_ workspace: SessionWindowController, name: String) throws {
        guard let path = UITestEvidence.directory, let window = workspace.window else { return }
        window.contentView?.displayIfNeeded()
        let directory = URL(fileURLWithPath: path); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory.appendingPathComponent(name + ".png").path]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }
}
