import AppKit
import SessionCore

@MainActor
final class WorkspaceToolbarView: NSView {
    private let menus: WorkspaceMenuController
    private let scope: WorkspaceMenuScope
    private var commands: [(WorkspaceToolbarButton, NSMenuItem)] = []
    private var completeViews: [(NSView, Bool)] = []
    private var compact = false
    private var themePopover: NSPopover?
    private var refreshTimer: Timer?
    private weak var workspace: SessionWindowController?
    private weak var inspectorButton: WorkspaceToolbarButton?
    private weak var filesButton: WorkspaceToolbarButton?
    private weak var layoutButton: WorkspaceMenuButton?
    init(menus: WorkspaceMenuController, workspace: SessionWindowController) {
        self.menus = menus; scope = WorkspaceMenuScope(system: false, owner: workspace)
        self.workspace = workspace
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("Docklark.CommandToolbar")
        let bar = HorizontalBar(height: 34, overlayScrolling: true)
        bar.scrollsVerticallyToHorizontally = true; bar.coordinatesButtonHover = true
        bar.contextMenuProvider = { [weak workspace] in workspace?.viewPreferences.visibilityMenu() ?? NSMenu() }
        compact = UserDefaults.standard.object(forKey: "Docklark.CompactToolbar") as? Bool ?? true
        if UserDefaults.standard.object(forKey: "Docklark.CompactToolbar") == nil { UserDefaults.standard.set(compact, forKey: "Docklark.CompactToolbar") }
        var views: [NSView] = []
        func tool(_ title: String, symbol: String, id: String, label: String? = nil, action: @escaping () -> Void) -> WorkspaceToolbarButton {
            let button = WorkspaceToolbarButton(frame: .zero); button.title = title; button.toolTip = title; button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button.imagePosition = label == nil ? .imageOnly : .imageLeading; button.isBordered = false; button.handler = action; button.identifier = NSUserInterfaceItemIdentifier(id); button.setAccessibilityLabel(title)
            if let label { button.title = label; button.font = .systemFont(ofSize: 12) }
            size(button, width: label.map { max(64, ($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width + 28) } ?? 28)
            return button
        }
        let center = tool(toolText("工具中心", "Tool center"), symbol: "square.grid.2x2", id: "Docklark.Toolbar.tools", label: toolText("工具", "Tools")) { [weak workspace] in
            guard let workspace else { return }; ToolCenterCoordinator.shared.show(store: workspace.store, workspace: workspace)
        }
        let inspector = tool(toolText("显示／隐藏资源面板", "Toggle resource inspector"), symbol: "sidebar.right", id: "Docklark.Toolbar.inspector", label: toolText("资源", "Resources")) { [weak workspace] in workspace?.toolPanels?.toggleInspector() }
        let files = tool(toolText("显示／隐藏文件面板", "Toggle file panel"), symbol: "rectangle.bottomthird.inset.filled", id: "Docklark.Toolbar.filesPanel", label: toolText("文件", "Files")) { [weak workspace] in workspace?.toolPanels?.toggleFiles() }
        inspectorButton = inspector; filesButton = files
        for button in [center, inspector, files] { views.append(button); completeViews.append((button, true)) }
        let connections = tool(toolText("连接侧栏", "Connections sidebar"), symbol: "sidebar.left", id: "Docklark.Toolbar.connectionSidebar", label: toolText("连接", "Connect")) { [weak workspace] in workspace?.toolPanels.toggleConnectionSidebar() }
        let switcher = tool(toolText("快速切换 · ⇧⌘P", "Quick switcher · ⇧⌘P"), symbol: "command", id: "Docklark.Toolbar.quickSwitch", label: toolText("切换", "Switch")) { [weak workspace] in workspace?.showQuickSwitcher() }
        let settings = tool(toolText("工作台设置与自动化", "Workbench settings & automation"), symbol: "slider.horizontal.3", id: "Docklark.Toolbar.workbenchSettings") { [weak workspace] in if let workspace { WorkbenchSettingsController.show(workspace: workspace) } }
        for button in [connections, switcher, settings] { views.append(button); completeViews.append((button, true)) }
        let workspaces = tool(toolText("工作区", "Workspaces"), symbol: "rectangle.3.group", id: "Docklark.Toolbar.savedWorkspaces", label: toolText("工作区", "Workspaces")) {}
        workspaces.handler = { [weak workspace, weak workspaces] in if let workspaces { workspace?.showWorkspacesMenu(workspaces) } }
        views.append(workspaces); completeViews.append((workspaces, true))
        let split = tool(toolText("分屏", "Split"), symbol: "rectangle.split.2x1", id: "Docklark.Toolbar.split", label: toolText("分屏", "Split")) {}
        split.handler = { [weak workspace, weak split, weak menus] in
            guard let workspace, let split, let menus else { return }; let menu = NSMenu()
            for command in [WorkspaceMenuCommand.splitRight, .splitBottom] {
                let item = menus.toolbarItem(command, scope: WorkspaceMenuScope(system: false, owner: workspace)); item.isEnabled = menus.toolbarEnabled(item, scope: WorkspaceMenuScope(system: false, owner: workspace)); menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: .zero, in: split)
        }
        views.append(split); completeViews.append((split, true))
        let layout = WorkspaceMenuButton(frame: .zero, pullsDown: true); layout.isBordered = false
        let layoutMenu = NSMenu(); layoutMenu.addItem(withTitle: toolText("布局", "Layout"), action: nil, keyEquivalent: "")
        layoutMenu.item(at: 0)?.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: nil)
        for preset in WorkspacePresentationPreset.allCases {
            layoutMenu.addItem(ActionMenuItem(preset.title) { [weak workspace] in workspace?.toolPanels?.applyPreset(preset) })
        }
        layout.menu = layoutMenu; layout.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: nil)
        layout.identifier = .init("Docklark.Toolbar.layout"); layout.setAccessibilityLabel(toolText("工作区布局", "Workspace layout"))
        layout.font = .systemFont(ofSize: 12)
        if let cell = layout.cell as? NSPopUpButtonCell { cell.imagePosition = .imageLeading; cell.altersStateOfSelectedItem = false }
        size(layout, width: L10n.language == .english ? 84 : 72); layoutButton = layout
        views.append(layout); completeViews.append((layout, true))

        for (index, group) in WorkspaceToolbarDefinition.groups.enumerated() {
            if index > 0 {
                let divider = NSBox(); divider.boxType = .separator
                divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
                divider.heightAnchor.constraint(equalToConstant: 18).isActive = true
                views.append(divider); completeViews.append((divider, false))
            }
            for definition in group {
                switch definition.entry {
                case .command(let command):
                    let item = menus.toolbarItem(command, scope: scope)
                    let button = WorkspaceToolbarButton(frame: .zero)
                    button.contextMenuProvider = bar.contextMenuProvider
                    button.title = item.title; button.imagePosition = .imageOnly; button.isBordered = false
                    button.image = NSImage(systemSymbolName: definition.symbol, accessibilityDescription: command.title)
                        ?? NSImage(systemSymbolName: "square", accessibilityDescription: command.title)
                    if [.smallerFont, .largerFont, .defaultFont].contains(command) {
                        button.image = button.image?.withLocale(Locale(identifier: "en"))
                    }
                    button.toolTip = item.title + Self.shortcutLabel(command.shortcut)
                    button.identifier = NSUserInterfaceItemIdentifier("Docklark.Toolbar." + command.rawValue)
                    button.setAccessibilityLabel(item.title)
                    button.handler = { [weak self, item] in
                        guard let self else { return }
                        self.menus.performToolbar(item, scope: self.scope); self.refresh()
                    }
                    if command == .find { button.title = toolText("查找", "Find"); button.imagePosition = .imageLeading; size(button, width: 64) } else { size(button) }
                    commands.append((button, item)); views.append(button)
                    completeViews.append((button, command == .find))
                case .submenu(let kind):
                    if kind == .terminalColors {
                        let button = tool(kind.title, symbol: definition.symbol, id: "Docklark.Toolbar.terminalColors") {}
                        button.handler = { [weak self, weak button, weak workspace] in
                            guard let self, let button, let workspace else { return }
                            if self.themePopover?.isShown == true { self.themePopover?.close(); return }
                            let popover = NSPopover(); popover.behavior = .transient
                            popover.contentViewController = ThemeCenterController(colors: workspace.colorSettings, sessionProvider: { [weak workspace] in workspace?.selected })
                            popover.contentSize = NSSize(width: 760, height: 600); self.themePopover = popover
                            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
                        }
                        views.append(button); completeViews.append((button, false)); continue
                    }
                    let button = WorkspaceMenuButton(frame: .zero, pullsDown: true)
                    button.contextMenuProvider = bar.contextMenuProvider
                    button.menu = menus.toolbarMenu(kind, scope: scope, symbol: definition.symbol)
                    button.isBordered = false
                    if let cell = button.cell as? NSPopUpButtonCell {
                        cell.altersStateOfSelectedItem = false; cell.imagePosition = .imageOnly
                    }
                    button.toolTip = kind.title; button.setAccessibilityLabel(kind.title)
                    button.identifier = NSUserInterfaceItemIdentifier("Docklark.Toolbar." + kind.rawValue)
                    size(button, width: 36); views.append(button); completeViews.append((button, false))
                case .separator: break
                }
            }
        }
        let more = WorkspaceMenuButton(frame: .zero, pullsDown: true); more.isBordered = false
        let overflow = NSMenu(); overflow.addItem(withTitle: "", action: nil, keyEquivalent: "")
        for section in WorkspaceMenuSection.allCases {
            let item = NSMenuItem(title: section.title, action: nil, keyEquivalent: ""); item.submenu = menus.makeMenu(section, scope: scope); overflow.addItem(item)
        }
        more.menu = overflow; more.toolTip = toolText("更多功能", "More tools"); more.setAccessibilityLabel(more.toolTip)
        more.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: more.toolTip)
        if let cell = more.cell as? NSPopUpButtonCell { cell.imagePosition = .imageOnly; cell.altersStateOfSelectedItem = false }
        size(more, width: 34); views.append(more)
        let mode = WorkspaceMenuButton(frame: .zero, pullsDown: true); mode.isBordered = false
        let choices = NSMenu(); choices.addItem(withTitle: "", action: nil, keyEquivalent: "")
        choices.addItem(ActionMenuItem(toolText("简洁工具栏", "Compact toolbar")) { [weak self] in self?.setCompact(true) })
        choices.addItem(ActionMenuItem(toolText("完整工具栏", "Full toolbar")) { [weak self] in self?.setCompact(false) })
        mode.menu = choices; mode.setAccessibilityLabel(toolText("工具栏模式", "Toolbar mode")); mode.toolTip = toolText("工具栏模式", "Toolbar mode")
        if let cell = mode.cell as? NSPopUpButtonCell { cell.imagePosition = .imageOnly; cell.altersStateOfSelectedItem = false }
        mode.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: mode.toolTip); size(mode, width: 34); views.append(mode)
        bar.replace(views); pin(bar, to: self); applyMode()
        NotificationCenter.default.addObserver(self, selector: #selector(toolbarModeChanged), name: .init("Docklark.ToolbarModeChanged"), object: nil)
        refresh()
    }
    private func setCompact(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: "Docklark.CompactToolbar")
        NotificationCenter.default.post(name: .init("Docklark.ToolbarModeChanged"), object: nil)
    }
    @objc private func toolbarModeChanged() { compact = UserDefaults.standard.bool(forKey: "Docklark.CompactToolbar"); applyMode() }
    private func applyMode() { for (view, keep) in completeViews { view.isHidden = compact && !keep } }
    required init?(coder: NSCoder) { fatalError("Use init(menus:workspace:)") }
    private func size(_ view: NSView, width: CGFloat = 28) {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
        view.heightAnchor.constraint(equalToConstant: 26).isActive = true
    }
    private static func shortcutLabel(_ shortcut: WorkspaceMenuShortcut?) -> String {
        guard let shortcut else { return "" }
        let symbols: [(WorkspaceMenuModifier, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return "  " + symbols.filter { shortcut.modifiers.contains($0.0) }.map(\.1).joined() + shortcut.key.uppercased()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow(); stop()
        guard window != nil else { return }
        refreshTimer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        if let refreshTimer { RunLoop.main.add(refreshTimer, forMode: .common) }
    }
    func refresh() {
        let panels = workspace?.toolPanels
        for (button, active) in [(inspectorButton, panels?.inspectorVisible == true), (filesButton, panels?.filesVisible == true)] {
            button?.contentTintColor = active ? .controlAccentColor : .labelColor
            button?.setAccessibilityValue(active ? toolText("已展开", "Expanded") : toolText("已收起", "Collapsed"))
        }
        for (index, preset) in WorkspacePresentationPreset.allCases.enumerated() {
            layoutButton?.menu?.item(at: index + 1)?.state = panels?.preset == preset ? .on : .off
        }
        layoutButton?.toolTip = panels?.preset.title
        for (button, item) in commands {
            button.isEnabled = menus.toolbarEnabled(item, scope: scope)
            if item.identifier?.rawValue == "Docklark.Command.defaultFont" {
                button.toolTip = item.title + "  ⌘0"; button.setAccessibilityLabel(item.title)
            }
            button.contentTintColor = item.state == .on ? .controlAccentColor : .labelColor
        }
    }
    func stop() { refreshTimer?.invalidate(); refreshTimer = nil }
}

@MainActor
class WorkspaceToolbarButton: WorkspaceHoverButton {
    var handler: (() -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); target = self; action = #selector(invoke) }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.makeKeyAndOrderFront(nil); super.mouseDown(with: event) }
    @objc private func invoke() { handler?() }
}

@MainActor
final class WorkspaceMenuButton: WorkspaceHoverPopUpButton {
    var contextMenuProvider: (() -> NSMenu)?
    override func menu(for event: NSEvent) -> NSMenu? { contextMenuProvider?() ?? super.menu(for: event) }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self); return
        }
        window?.makeKeyAndOrderFront(nil); super.mouseDown(with: event)
    }
}
