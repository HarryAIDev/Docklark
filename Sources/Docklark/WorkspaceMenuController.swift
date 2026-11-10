import AppKit
import SessionCore

/// An explicit scope is essential: a closed in-window menu must never fall back to another workspace.
@MainActor
final class WorkspaceMenuScope {
    let isSystem: Bool
    weak var owner: SessionWindowController?
    init(system: Bool, owner: SessionWindowController? = nil) { isSystem = system; self.owner = owner }
}

@MainActor
final class WorkspaceCommandMenu: NSMenu {
    enum Contents { case section(WorkspaceMenuSection), submenu(WorkspaceMenuSubmenu) }
    let contents: Contents
    let scope: WorkspaceMenuScope
    let pullDown: Bool
    var toolbarSymbol: String?
    init(title: String, contents: Contents, scope: WorkspaceMenuScope, pullDown: Bool = false) {
        self.contents = contents; self.scope = scope; self.pullDown = pullDown
        super.init(title: title)
    }
    required init(coder: NSCoder) { fatalError("Use init(title:contents:scope:)") }
}

@MainActor
private final class WorkspaceCommandBinding: NSObject {
    let command: WorkspaceMenuCommand
    let scope: WorkspaceMenuScope
    init(_ command: WorkspaceMenuCommand, _ scope: WorkspaceMenuScope) { self.command = command; self.scope = scope }
}

@MainActor
final class WorkspaceMenuController: NSObject, NSMenuDelegate, NSMenuItemValidation {
    private let appearance: AppearanceSettings
    private let store: CatalogStore
    private let windows: () -> [SessionWindowController]
    private let newWindow: () -> Void
    private let manageConnections: () -> Void
    private let manageCommands: () -> Void
    private let showHelp: () -> Void
    private let showAbout: () -> Void
    private let showPasswordMigration: () -> Void
    private let isQuitting: () -> Bool
    private let languageSettings = LanguageSettings()
    // Injectable without asking a headless test runner to own the macOS key window.
    var keyWindow: () -> NSWindow? = { NSApp.keyWindow }
    var responderTarget: (Selector, NSMenuItem) -> Any? = { NSApp.target(forAction: $0, to: nil, from: $1) }
    var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }

    init(appearance: AppearanceSettings, store: CatalogStore,
         windows: @escaping () -> [SessionWindowController], newWindow: @escaping () -> Void,
         manageConnections: @escaping () -> Void, manageCommands: @escaping () -> Void,
         showHelp: @escaping () -> Void, showAbout: @escaping () -> Void,
         isQuitting: @escaping () -> Bool = { false }, showPasswordMigration: @escaping () -> Void = {}) {
        self.appearance = appearance; self.store = store; self.windows = windows; self.newWindow = newWindow
        self.manageConnections = manageConnections; self.manageCommands = manageCommands
        self.showHelp = showHelp; self.showAbout = showAbout; self.isQuitting = isQuitting
        self.showPasswordMigration = showPasswordMigration
        super.init()
    }

    func installSystemMenu() {
        let root = NSMenu()
        let scope = WorkspaceMenuScope(system: true)
        let app = NSMenu(title: AppIdentity.name)
        app.addItem(commandItem(.about, scope: scope))
        addAction(L10n.text("workspace_menu_controller.check_for_updates"), to: app) { [weak self] in
            self?.openLink(URL(string: "https://github.com/HarryAIDev/Docklark/releases")!)
        }
        app.addItem(languageSettings.makeMenuItem())
        app.addItem(commandItem(.workbenchSettings, scope: scope))
        let vaultTitle = LegacyCredentialSources.enabled ? toolText("凭据库与迁移…", "Credential vault & migration…") : toolText("凭据库…", "Credential vault…")
        let migration = NSMenuItem(title: vaultTitle, action: #selector(migratePasswords), keyEquivalent: "")
        migration.target = self; app.addItem(migration)
        app.addItem(.separator())
        let services = NSMenu(title: L10n.text("workspace_menu_controller.services"))
        let servicesItem = NSMenuItem(title: L10n.text("workspace_menu_controller.services"), action: nil, keyEquivalent: "")
        servicesItem.submenu = services; app.addItem(servicesItem); NSApp.servicesMenu = services
        app.addItem(.separator())
        app.addItem(withTitle: L10n.text("workspace_menu_controller.hide_docklark"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: L10n.text("workspace_menu_controller.hide_others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: L10n.text("workspace_menu_controller.show_all"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: L10n.text("workspace_menu_controller.quit_docklark"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem(title: AppIdentity.name, action: nil, keyEquivalent: "")
        appItem.submenu = app; root.addItem(appItem)
        for section in WorkspaceMenuSection.allCases {
            let item = NSMenuItem(title: section.title, action: nil, keyEquivalent: "")
            let menu = makeMenu(section, scope: scope)
            item.submenu = menu; root.addItem(item)
            if section == .help { NSApp.helpMenu = menu }
        }
        // The shared "工作窗口" submenu supplies our window list on both surfaces.
        // Do not let AppKit append a second, system-only list while we rebuild menus.
        NSApp.windowsMenu = nil
        NSApp.mainMenu = root
    }

    func installMenuRow(in workspace: SessionWindowController) {
        // Kept as the application installation entry point. No titlebar menu accessory remains.
        workspace.installCommandToolbar(menus: self)
    }

    func toolbarMenu(_ kind: WorkspaceMenuSubmenu, scope: WorkspaceMenuScope, symbol: String) -> NSMenu {
        let menu = WorkspaceCommandMenu(title: kind.title, contents: .submenu(kind), scope: scope, pullDown: true)
        menu.toolbarSymbol = symbol; menu.delegate = self; populate(menu); return menu
    }
    func toolbarMenuEnabled(_ kind: WorkspaceMenuSubmenu, in workspace: SessionWindowController) -> Bool {
        switch kind {
        case .keyboard: return workspace.selected != nil
        case .recents: return recentEntries(in: workspace).contains { resolveRecent($0, in: workspace) != nil }
        default: return true
        }
    }
    func toolbarItem(_ command: WorkspaceMenuCommand, scope: WorkspaceMenuScope) -> NSMenuItem {
        commandItem(command, scope: scope)
    }
    func toolbarEnabled(_ item: NSMenuItem, scope: WorkspaceMenuScope) -> Bool {
        guard workspace(for: scope) != nil else { return false }
        if item.target == nil, let action = item.action {
            guard let target = responderTarget(action, item) else { return false }
            if let validator = target as? NSMenuItemValidation { return validator.validateMenuItem(item) }
            if let validator = target as? NSUserInterfaceValidations { return validator.validateUserInterfaceItem(item) }
            return true
        }
        return validateMenuItem(item)
    }
    func performToolbar(_ item: NSMenuItem, scope: WorkspaceMenuScope) {
        guard toolbarEnabled(item, scope: scope) else { return }
        if item.target == nil, let action = item.action { NSApp.sendAction(action, to: nil, from: item) }
        else { performCommand(item) }
    }

    func makeMenu(_ section: WorkspaceMenuSection, scope: WorkspaceMenuScope, pullDown: Bool = false) -> WorkspaceCommandMenu {
        let menu = WorkspaceCommandMenu(title: section.title, contents: .section(section), scope: scope, pullDown: pullDown)
        menu.delegate = self; populate(menu); return menu
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if let menu = menu as? WorkspaceCommandMenu { populate(menu) }
    }
    private func populate(_ menu: WorkspaceCommandMenu) {
        menu.removeAllItems(); menu.autoenablesItems = true
        if menu.pullDown {
            let title = menu.addItem(withTitle: menu.toolbarSymbol == nil ? menu.title : "", action: nil, keyEquivalent: "")
            if let symbol = menu.toolbarSymbol { title.image = NSImage(systemSymbolName: symbol, accessibilityDescription: menu.title) }
        }
        switch menu.contents {
        case .section(let section):
            for entry in section.entries {
                switch entry {
                case .command(let command): menu.addItem(commandItem(command, scope: menu.scope))
                case .separator: menu.addItem(.separator())
                case .submenu(let kind):
                    let sub = WorkspaceCommandMenu(title: kind.title, contents: .submenu(kind), scope: menu.scope)
                    sub.delegate = self; populate(sub)
                    let item = NSMenuItem(title: kind.title, action: nil, keyEquivalent: "")
                    item.submenu = sub; menu.addItem(item)
                }
            }
        case .submenu(let kind): populateSubmenu(kind, menu: menu)
        }
    }

    func workspace(for scope: WorkspaceMenuScope) -> SessionWindowController? {
        guard !isQuitting(), NSApp.modalWindow == nil else { return nil }
        let key = keyWindow()
        let candidate = scope.isSystem ? windows().first(where: { $0.window === key }) : scope.owner
        guard let candidate, let window = candidate.window, key === window,
              windows().contains(where: { $0 === candidate }), candidate.acceptsSessionMoves else { return nil }
        return candidate
    }
    private func actionWindow(for scope: WorkspaceMenuScope) -> NSWindow? {
        guard !isQuitting(), NSApp.modalWindow == nil else { return nil }
        let window = scope.isSystem ? keyWindow() : workspace(for: scope)?.window
        guard let window, window.attachedSheet == nil else { return nil }
        return window
    }
    private func commandItem(_ command: WorkspaceMenuCommand, scope: WorkspaceMenuScope) -> NSMenuItem {
        let shortcut = command.shortcut
        let item = NSMenuItem(title: command.title, action: #selector(performCommand(_:)), keyEquivalent: shortcut?.key ?? "")
        item.identifier = NSUserInterfaceItemIdentifier("Docklark.Command." + command.rawValue)
        if let shortcut {
            item.keyEquivalentModifierMask = shortcut.modifiers.reduce(NSEvent.ModifierFlags()) { result, flag in
                let modifier: NSEvent.ModifierFlags = switch flag {
                case .command: .command
                case .shift: .shift
                case .control: .control
                case .option: .option
                }
                return result.union(modifier)
            }
        }
        item.representedObject = WorkspaceCommandBinding(command, scope)
        if let action = command.responderAction {
            item.action = NSSelectorFromString(action); item.target = nil
        } else {
            item.target = self
            item.isEnabled = validateMenuItem(item)
        }
        if command == .defaultFont {
            item.title = WorkspaceMenuCommand.defaultFont.title.replacingOccurrences(of: "14", with: String(Int(TerminalTypographySettings.shared.font.pointSize)))
        }
        if command == .splitRight || command == .splitBottom {
            item.toolTip = L10n.text("workspace_menu_controller.move_this_tab_into_a_new_split_pane_without")
        }
        return item
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(migratePasswords) { return !isQuitting() && store.loadError == nil }
        guard let binding = item.representedObject as? WorkspaceCommandBinding else { return false }
        let command = binding.command
        if command == .selectAll {
            guard !isQuitting(), binding.scope.isSystem || workspace(for: binding.scope) != nil else { return false }
            if keyWindow()?.firstResponder is DocklarkTerminalView { return true }
            return NSApp.target(forAction: NSSelectorFromString("selectAll:"), to: nil, from: item) != nil
        }
        guard !isQuitting(), NSApp.modalWindow == nil else { return false }
        let workspace = workspace(for: binding.scope)
        let session = workspace?.selected
        switch command {
        case .workbenchSettings, .quickSwitch, .connectionSidebar, .saveWorkspace: return workspace != nil
        case .newWindow, .connections, .commands, .configurationFolder, .help, .website, .reportIssue, .openLogs, .exportLogs, .about, .opacity, .bringAllToFront, .terminalHistory:
            return true
        case .closeTab:
            item.title = workspace == nil ? L10n.text("common.close_window") : binding.command.title
            if let workspace, let id = workspace.selectedTabID { return workspace.canCloseTab(id) }
            return actionWindow(for: binding.scope)?.styleMask.contains(.closable) == true
        case .duplicateTab: return workspace.flatMap { w in w.selectedTabID.map { w.canMove($0) } } ?? false
        case .lockTab:
            guard let workspace, let id = workspace.selectedTabID else { return false }
            item.state = workspace.tab(id)?.isLocked == true ? .on : .off
            item.title = L10n.text(item.state == .on ? "workspace.unlock_tab" : "workspace.lock_tab")
            return workspace.acceptsSessionMoves
        case .closeOtherTabs, .closeRightTabs, .closeGroup, .closeAllTabs:
            guard let workspace, let id = workspace.selectedTabID else { return false }
            return !workspace.closeCandidates(closeScope(command), relativeTo: id).isEmpty
        case .closeWindow:
            return actionWindow(for: binding.scope)?.styleMask.contains(.closable) == true
        case .minimize:
            return actionWindow(for: binding.scope)?.styleMask.contains(.miniaturizable) == true
        case .zoom:
            return actionWindow(for: binding.scope)?.styleMask.contains(.resizable) == true
        case .newConnection: return workspace != nil && store.loadError == nil
        case .newTab: return workspace != nil || (binding.scope.isSystem && keyWindow() == nil)
        case .disconnect: return session?.canDisconnect == true
        case .reconnect: return workspace?.allowsConnections == true && session?.isClosing == false
        case .upload: return session?.canUpload == true
        case .fileTransfer:
            item.toolTip = session?.auxiliaryUnavailableReason ?? L10n.text("workspace_menu_controller.open_sftp_for_the_current_ssh_endpoint_independently_of")
            return session?.canOpenSFTP == true
        case .resetTerminal: return session != nil && session?.isTransferring == false
        case .enableShellIntegration: return session?.canSendCommands == true
        case .networkAccess: return session != nil && session?.isClosing == false
        case .localShell: return session?.state == .disconnected || session?.state == .localFailed
        case .previousCommand, .nextCommand, .selectCommandOutput: return session != nil
        case .terminalDirectory: return session?.canOpenSFTP == true && session?.shellIntegration.directory != nil
        case .find: return session != nil
        case .clearSelection: return session?.terminal.selectionActive == true
        case .largerFont: return session != nil && session!.terminal.font.pointSize < 48
        case .smallerFont: return session != nil && session!.terminal.font.pointSize > 8
        case .defaultFont:
            item.title = WorkspaceMenuCommand.defaultFont.title.replacingOccurrences(of: "14", with: String(Int(TerminalTypographySettings.shared.font.pointSize)))
            return session != nil
        case .focusTerminal, .renameTab: return session != nil
        case .focusComposer: return workspace != nil
        case .alwaysOnTop:
            item.state = workspace?.window?.level == .floating ? .on : .off
            return workspace != nil && workspace?.window?.styleMask.contains(.fullScreen) == false
        case .fullScreen:
            let fullScreen = workspace?.window?.styleMask.contains(.fullScreen) == true
            item.state = fullScreen ? .on : .off; item.title = fullScreen ? L10n.text("workspace_menu_controller.exit_full_screen") : L10n.text("workspace_menu_controller.enter_full_screen")
            return workspace != nil
        case .previousTab, .nextTab:
            return workspace.flatMap { $0.layout.pane($0.layout.activePane)?.tabs.count }.map { $0 > 1 } ?? false
        case .splitRight, .splitBottom:
            guard let workspace, let id = workspace.selectedTabID else { return false }
            return SessionMoveCoordinator.shared.canDrop(id, from: workspace, to: workspace,
                pane: workspace.layout.activePane, edge: command == .splitRight ? .right : .bottom)
        case .detachTab:
            guard let workspace, let id = workspace.selectedTabID else { return false }
            return workspace.canMove(id) && workspace.onCreateDetachedWindow != nil
        case .undo, .redo, .cut, .copy, .paste, .selectAll: return false // Native responders own these.
        }
    }
    @objc private func migratePasswords() { showPasswordMigration() }

    @objc func performCommand(_ item: NSMenuItem) {
        guard let binding = item.representedObject as? WorkspaceCommandBinding, validateMenuItem(item) else { return }
        let workspace = workspace(for: binding.scope)
        let session = workspace?.selected
        RuntimeLog.shared.record(.info, "ui", "menu_action", fields: ["action": binding.command.rawValue,
            "tab": session?.id.uuidString ?? "none"])
        let trace = RuntimeTrace("ui", "menu_dispatch", fields: ["action": binding.command.rawValue,
            "tab": session?.id.uuidString ?? "none", "system_menu": String(binding.scope.isSystem)])
        defer { trace.finish("returned") }
        switch binding.command {
        case .workbenchSettings: if let workspace { WorkbenchSettingsController.show(workspace: workspace) }
        case .quickSwitch: workspace?.showQuickSwitcher()
        case .connectionSidebar: workspace?.toolPanels.toggleConnectionSidebar()
        case .saveWorkspace: workspace?.saveNamedWorkspace()
        case .newWindow: newWindow()
        case .connections: manageConnections()
        case .commands: manageCommands()
        case .help: showHelp()
        case .openLogs: RuntimeDiagnostics.shared.openDirectory()
        case .exportLogs: RuntimeDiagnostics.shared.exportLogs()
        case .about: showAbout()
        case .website: NSWorkspace.shared.open(AppIdentity.website)
        case .reportIssue: NSWorkspace.shared.open(URL(string: "https://github.com/HarryAIDev/Docklark/issues")!)
        case .configurationFolder: NSWorkspace.shared.activateFileViewerSelecting([store.file.url])
        case .opacity: WindowOpacitySettings.shared.showSettings()
        case .terminalHistory: TerminalHistorySettings.shared.showSettings()
        case .newConnection: workspace?.createConnection()
        case .newTab:
            if let workspace { workspace.addHomeTab() } else { newWindow() }
        case .closeTab:
            if let workspace { workspace.closeSelected() } else { actionWindow(for: binding.scope)?.performClose(nil) }
        case .closeWindow: actionWindow(for: binding.scope)?.performClose(nil)
        case .disconnect: workspace?.disconnectSelected()
        case .reconnect: workspace?.reconnectSelected()
        case .upload: session?.requestUpload()
        case .fileTransfer: if let session { SFTPBrowserCoordinator.shared.open(session) }
        case .resetTerminal: session?.resetTerminal()
        case .enableShellIntegration: session?.chooseShellIntegration()
        case .networkAccess:
            if let session {
                let ticket = session.inputGeneration
                LocalNetworkAccess.shared.request(host: session.configuration.host, port: session.configuration.port) { [weak session] in
                    guard let session, session.inputGeneration == ticket, !session.isClosing, !session.state.isRemote else { return }
                    session.reconnect()
                }
            }
        case .localShell: session?.startLocalShell()
        case .previousCommand: session?.navigateCommand(backward: true)
        case .nextCommand: session?.navigateCommand(backward: false)
        case .selectCommandOutput: _ = session?.terminal.selectLastCommandOutput()
        case .terminalDirectory: if let session { SFTPBrowserCoordinator.shared.openTerminalDirectory(session) }
        case .find: workspace?.showSearch(presentation: .inline)
        case .renameTab: workspace?.renameSelected()
        case .duplicateTab: if let id = workspace?.selectedTabID { _ = workspace?.duplicateTab(id) }
        case .lockTab: if let id = workspace?.selectedTabID { workspace?.toggleTabLock(id) }
        case .closeOtherTabs, .closeRightTabs, .closeGroup, .closeAllTabs:
            if let workspace, let id = workspace.selectedTabID {
                workspace.closeTabs(workspace.closeCandidates(closeScope(binding.command), relativeTo: id))
            }
        case .previousTab: workspace?.selectRelative(-1)
        case .nextTab: workspace?.selectRelative(1)
        case .selectAll:
            if let terminal = keyWindow()?.firstResponder as? DocklarkTerminalView {
                terminal.selectAll(); terminal.copyUserSelection()
            } else { NSApp.sendAction(NSSelectorFromString("selectAll:"), to: nil, from: item) }
        case .clearSelection: session?.terminal.selectNone()
        case .largerFont, .smallerFont, .defaultFont:
            guard let terminal = session?.terminal else { return }
            let size = binding.command == .defaultFont ? Double(TerminalTypographySettings.shared.font.pointSize) :
                WorkspaceMenuRules.fontSize(current: Double(terminal.font.pointSize), delta: binding.command == .largerFont ? 1 : -1)
            terminal.font = NSFontManager.shared.convert(terminal.font, toSize: CGFloat(size))
        case .focusTerminal: workspace?.focusSelected()
        case .focusComposer: workspace?.focusComposer()
        case .alwaysOnTop:
            if let window = workspace?.window { window.level = window.level == .floating ? .normal : .floating }
        case .fullScreen:
            if let window = workspace?.window {
                if !window.styleMask.contains(.fullScreen) { window.level = .normal }
                window.toggleFullScreen(nil)
            }
        case .minimize: actionWindow(for: binding.scope)?.performMiniaturize(nil)
        case .zoom: actionWindow(for: binding.scope)?.performZoom(nil)
        case .bringAllToFront: NSApp.arrangeInFront(nil)
        case .splitRight, .splitBottom:
            guard let workspace, let id = workspace.selectedTabID else { return }
            SessionMoveCoordinator.shared.move(id, from: workspace, to: workspace,
                pane: workspace.layout.activePane, edge: binding.command == .splitRight ? .right : .bottom)
        case .detachTab:
            guard let workspace, let id = workspace.selectedTabID, workspace.canMove(id),
                  let target = workspace.onCreateDetachedWindow?() else { return }
            if !SessionMoveCoordinator.shared.move(id, from: workspace, to: target, pane: target.layout.activePane) {
                target.window?.close()
            }
        case .undo, .redo, .cut, .copy, .paste: break
        }
    }

    private func addAction(_ title: String, to menu: NSMenu, enabled: Bool = true, checked: Bool = false,
                           action: @escaping () -> Void) {
        let item = ActionMenuItem(title) { [weak self] in
            guard let self, !self.isQuitting(), NSApp.modalWindow == nil else { return }
            action()
        }
        item.isEnabled = enabled; item.state = checked ? .on : .off; menu.addItem(item)
    }
    private func placeholder(_ text: String, in menu: NSMenu) {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: ""); item.isEnabled = false; menu.addItem(item)
    }
    private func closeScope(_ command: WorkspaceMenuCommand) -> TabCloseScope {
        switch command {
        case .closeOtherTabs: .others
        case .closeRightTabs: .right
        case .closeGroup: .group
        default: .window
        }
    }
    private func moveItems(from source: NSMenu, to menu: NSMenu) {
        menu.autoenablesItems = source.autoenablesItems
        for item in source.items { source.removeItem(item); menu.addItem(item) }
    }
    private func populateSubmenu(_ kind: WorkspaceMenuSubmenu, menu: WorkspaceCommandMenu) {
        menu.autoenablesItems = false
        let scope = menu.scope
        let workspace = workspace(for: scope)
        switch kind {
        case .interfaceRows: moveItems(from: (workspace?.viewPreferences ?? .shared).visibilityMenu(), to: menu)
        case .tabDisplay: moveItems(from: (workspace?.viewPreferences ?? .shared).tabDisplayMenu(), to: menu)
        case .tabArrangement:
            if let workspace { moveItems(from: workspace.arrangementMenu(), to: menu) }
        case .tabSort:
            if let workspace, let id = workspace.selectedTabID { moveItems(from: workspace.tabSortMenu(id), to: menu) }
        case .appearance:
            // Build from current settings whenever either surface opens; no stale check marks.
            moveItems(from: appearance.makeMenu(), to: menu)
        case .terminalColors: moveItems(from: TerminalColorSettings.shared.makeMenu(), to: menu)
        case .terminalBehavior: moveItems(from: (workspace?.selected?.preferences ?? .shared).menu(), to: menu)
        case .keyboard:
            if let submenu = workspace?.selected?.terminal.makeKeyboardMenu().submenu { moveItems(from: submenu, to: menu) }
            else { placeholder(L10n.text("workspace_menu_controller.select_a_terminal_tab_first"), in: menu) }
        case .recents:
            guard let workspace else { placeholder(L10n.text("workspace_menu_controller.activate_a_workspace_window_first"), in: menu); return }
            for entry in recentEntries(in: workspace) {
                guard let profile = resolveRecent(entry, in: workspace) else { continue }
                addAction(WorkspaceMenuRules.displayTitle(profile.name), to: menu) { [weak self] in
                    guard let self, let workspace = self.workspace(for: scope),
                          workspace.recents.value.entries.contains(entry),
                          let current = self.resolveRecent(entry, in: workspace) else { return }
                    workspace.open(current)
                }
            }
            if menu.items.count == (menu.pullDown ? 1 : 0) { placeholder(L10n.text("workspace_menu_controller.no_recent_connections"), in: menu) }
        case .openTabs:
            guard let workspace else { placeholder(L10n.text("workspace_menu_controller.activate_a_workspace_window_first"), in: menu); return }
            for (index, id) in workspace.layout.tabs.enumerated() {
                guard let tab = workspace.tab(id) else { continue }
                let title = tab.session?.displayName ?? L10n.text("common.quick_connect")
                addAction("\(index + 1)  " + WorkspaceMenuRules.displayTitle(title), to: menu, checked: id == workspace.selectedTabID) { [weak self] in
                    guard let workspace = self?.workspace(for: scope), workspace.tab(id) != nil else { return }
                    workspace.select(id)
                }
            }
        case .workspaces:
            for windowController in windows() {
                guard let window = windowController.window else { continue }
                addAction(WorkspaceMenuRules.displayTitle(window.title), to: menu, checked: window === keyWindow()) { [weak self, weak windowController] in
                    guard let self, let controller = windowController, self.windows().contains(where: { $0 === controller }),
                          let window = controller.window else { return }
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    window.makeKeyAndOrderFront(nil)
                }
            }
            if menu.items.isEmpty { placeholder(L10n.text("workspace_menu_controller.no_workspace_windows"), in: menu) }
        case .tabColor:
            guard let workspace, let id = workspace.selectedTabID, let tab = workspace.tab(id) else {
                placeholder(L10n.text("workspace_menu_controller.select_a_tab_first"), in: menu); return
            }
            addAction(L10n.text("common.custom_color"), to: menu) { [weak self] in self?.workspace(for: scope)?.chooseTabColor(id) }
            addAction(L10n.text("workspace_menu_controller.use_connection_default_color"), to: menu, checked: tab.appearance.colorOverride == nil) { [weak self] in
                self?.workspace(for: scope)?.setTabColor(nil, for: id)
            }
            addAction(L10n.text("workspace_menu_controller.save_as_connection_default_color"), to: menu, enabled: workspace.savedProfile(for: id) != nil && store.loadError == nil) { [weak self] in
                _ = self?.workspace(for: scope)?.saveTabColorAsDefault(id)
            }
        case .monitor: populateMonitor(menu)
        case .logLevel: moveItems(from: RuntimeLogMenu.make(), to: menu)
        }
    }
    private func recentEntries(in workspace: SessionWindowController) -> ArraySlice<RecentConnection> {
        workspace.recents.value.entries.prefix(20)
    }
    private func resolveRecent(_ entry: RecentConnection, in workspace: SessionWindowController) -> ConnectionProfile? {
        switch entry {
        case .saved(let id): return workspace.store.value.connections.first { $0.id == id }
        // A temporary profile gets a new UUID each time. Its stable identity is the saved endpoint.
        case .temporary(let target): return try? target.profile()
        }
    }
    private func populateMonitor(_ menu: WorkspaceCommandMenu) {
        let preferences = ResourceMonitorPreferences.shared
        let scope = menu.scope
        let session = workspace(for: scope)?.selected
        let ready = preferences.isEnabled && session?.resourceMonitorTarget != nil && session?.isTransferring == false
        addAction(L10n.text("workspace_menu_controller.refresh_current_tab_now"), to: menu, enabled: ready) { [weak self] in
            guard preferences.isEnabled, let workspace = self?.workspace(for: scope),
                  workspace.selected?.resourceMonitorTarget != nil, workspace.selected?.isTransferring == false else { return }
            workspace.panes[workspace.layout.activePane]?.resourceMonitor.refreshNow()
        }
        addAction(preferences.isEnabled ? L10n.text("workspace_menu_controller.pause_monitoring_all_windows") : L10n.text("workspace_menu_controller.resume_monitoring_all_windows"), to: menu) {
            preferences.setEnabled(!preferences.isEnabled)
        }
        menu.addItem(.separator()); placeholder(L10n.text("common.refresh_interval_global_setting"), in: menu)
        for seconds in [1, 2, 5, 10, 30, 60] {
            addAction(L10n.plural("resource_monitor_bar.seconds", count: seconds) + (seconds == 5 ? L10n.text("common.default") : ""), to: menu, checked: preferences.interval == seconds) {
                _ = preferences.setInterval(seconds)
            }
        }
        addAction(L10n.text("common.custom_interval"), to: menu) { [weak self] in self?.customMonitorInterval() }
    }
    private func customMonitorInterval() {
        let preferences = ResourceMonitorPreferences.shared
        let input = NSTextField(string: String(preferences.interval)); input.frame.size = NSSize(width: 220, height: 26)
        let alert = NSAlert(); alert.messageText = L10n.text("common.monitoring_refresh_interval")
        alert.informativeText = L10n.text("resource_monitor_bar.enter_a_whole_number_from_1_to_3600_seconds")
        alert.accessoryView = input; alert.addButton(withTitle: L10n.text("common.save")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = input
        while alert.runModal() == .alertFirstButtonReturn {
            let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
               let seconds = Int(text), preferences.setInterval(seconds) { return }
            message(L10n.text("common.invalid_refresh_interval"), L10n.text("resource_monitor_bar.enter_a_whole_number_from_1_to_3600_seconds_2"))
        }
    }
}
