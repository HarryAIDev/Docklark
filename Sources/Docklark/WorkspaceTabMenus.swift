import AppKit
import SessionCore

enum TabCloseScope: String, CaseIterable {
    case others, right, group, window
    var title: String { L10n.text("workspace.close." + rawValue) }
}

@MainActor
extension SessionWindowController {
    func closeCandidates(_ scope: TabCloseScope, relativeTo id: UUID) -> [UUID] {
        guard let pane = layout.containing(id) else { return [] }
        let ids: [UUID]
        switch scope {
        case .others: ids = pane.tabs.filter { $0 != id }
        case .right: ids = Array(pane.tabs.dropFirst((pane.tabs.firstIndex(of: id) ?? pane.tabs.count) + 1))
        case .group: ids = pane.tabs
        case .window: ids = layout.tabs
        }
        return ids.filter { canCloseTab($0) }
    }
    func splitTab(_ id: UUID, edge: PaneEdge) {
        guard let pane = layout.containing(id) else { return }
        _ = SessionMoveCoordinator.shared.move(id, from: self, to: self, pane: pane.id, edge: edge)
    }
    func detachTab(_ id: UUID) {
        guard canMove(id), let target = onCreateDetachedWindow?() else { return }
        if !SessionMoveCoordinator.shared.move(id, from: self, to: target, pane: target.layout.activePane) { target.window?.close() }
    }
    func arrangementMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.text("workspace.arrangement")); menu.autoenablesItems = false
        for arrangement in WorkspaceArrangement.allCases {
            let item = ActionMenuItem(arrangement.title) { [weak self] in self?.arrange(arrangement) }
            item.isEnabled = canArrange(arrangement); menu.addItem(item)
        }
        return menu
    }
    func tabSortMenu(_ id: UUID) -> NSMenu {
        let menu = NSMenu(title: L10n.text("workspace.sort_tabs")); menu.autoenablesItems = false
        for byHost in [false, true] {
            let item = ActionMenuItem(L10n.text(byHost ? "workspace.sort_host" : "workspace.sort_name")) { [weak self] in
                guard let self, self.acceptsSessionMoves, let pane = self.layout.containing(id) else { return }
                self.sortTabs(in: pane.id, byHost: byHost)
            }
            item.isEnabled = (layout.containing(id)?.tabs.count ?? 0) > 1; menu.addItem(item)
        }
        return menu
    }
}

@MainActor
enum WorkspaceTabMenus {
    static func make(workspace: SessionWindowController, id: UUID, colors: NSMenu) -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        func item(_ title: String, enabled: Bool = true, action: @escaping (SessionWindowController) -> Void) {
            let value = ActionMenuItem(title) { [weak workspace] in
                guard let workspace, workspace.acceptsSessionMoves, workspace.tab(id) != nil else { return }
                action(workspace)
            }
            value.isEnabled = enabled && workspace.acceptsSessionMoves; menu.addItem(value)
        }
        func submenu(_ title: String, _ child: NSMenu) {
            let value = NSMenuItem(title: title, action: nil, keyEquivalent: ""); value.submenu = child; menu.addItem(value)
        }
        let session = workspace.session(id)
        if let lease = session?.codexLease {
            item(toolText("结束 \(lease.agent) 控制", "End \(lease.agent) control")) { workspace in
                guard let target = workspace.session(id), target.codexLease === lease else { return }
                target.endCodexControl()
            }
            menu.addItem(.separator())
        }
        item(L10n.text("workspace_menu_definition.new_tab_quick_connect")) { $0.addHomeTab(nextTo: id) }
        item(L10n.text("workspace.duplicate_session"), enabled: workspace.canMove(id)) { _ = $0.duplicateTab(id) }
        menu.addItem(.separator())
        item(L10n.text("common.reconnect"), enabled: session != nil && session?.isClosing == false) { $0.reconnect(id) }
        item(L10n.text("workspace_menu_definition.disconnect"), enabled: session?.canDisconnect == true) { $0.disconnect(id) }
        item(L10n.text("workspace_menu_definition.rename_tab"), enabled: session != nil) { $0.renameTab(id) }
        menu.addItem(.separator())
        for edge in [PaneEdge.right, .bottom] {
            let pane = workspace.layout.containing(id)?.id
            let enabled = pane.map { SessionMoveCoordinator.shared.canDrop(id, from: workspace, to: workspace, pane: $0, edge: edge) } ?? false
            item(L10n.text(edge == .right ? "workspace_menu_definition.split_vertically" : "workspace_menu_definition.split_horizontally"), enabled: enabled) { $0.splitTab(id, edge: edge) }
        }
        item(L10n.text("workspace_menu_definition.move_tab_to_new_window"), enabled: workspace.canMove(id) && workspace.onCreateDetachedWindow != nil) { $0.detachTab(id) }
        submenu(L10n.text("workspace.arrangement"), workspace.arrangementMenu())
        submenu(L10n.text("workspace.sort_tabs"), workspace.tabSortMenu(id))
        menu.addItem(.separator())
        item(L10n.text(workspace.tab(id)?.isLocked == true ? "workspace.unlock_tab" : "workspace.lock_tab")) { $0.toggleTabLock(id) }
        item(L10n.text("workspace.close_current"), enabled: workspace.canCloseTab(id)) { $0.closeTab(id) }
        for scope in TabCloseScope.allCases {
            item(scope.title, enabled: !workspace.closeCandidates(scope, relativeTo: id).isEmpty) {
                $0.closeTabs($0.closeCandidates(scope, relativeTo: id))
            }
        }
        menu.addItem(.separator())
        submenu(L10n.text("workspace.tab_display"), workspace.viewPreferences.tabDisplayMenu())
        submenu(L10n.text("common.tab_color"), colors)
        return menu
    }
}
