import AppKit
import SessionCore

@MainActor
final class WorkspaceToolbarView: NSView {
    private let menus: WorkspaceMenuController
    private let scope: WorkspaceMenuScope
    private var commands: [(WorkspaceToolbarButton, NSMenuItem)] = []
    private var refreshTimer: Timer?
    init(menus: WorkspaceMenuController, workspace: SessionWindowController) {
        self.menus = menus; scope = WorkspaceMenuScope(system: false, owner: workspace)
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("Docklark.CommandToolbar")
        let bar = HorizontalBar(height: 34, overlayScrolling: true)
        bar.contextMenuProvider = { [weak workspace] in workspace?.viewPreferences.visibilityMenu() ?? NSMenu() }
        var views: [NSView] = []
        for (index, group) in WorkspaceToolbarDefinition.groups.enumerated() {
            if index > 0 {
                let divider = NSBox(); divider.boxType = .separator
                divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
                divider.heightAnchor.constraint(equalToConstant: 18).isActive = true
                views.append(divider)
            }
            for definition in group {
                switch definition.entry {
                case .command(let command):
                    let item = menus.toolbarItem(command, scope: scope)
                    let button = WorkspaceToolbarButton(frame: .zero)
                    button.contextMenuProvider = bar.contextMenuProvider
                    button.title = command.title; button.imagePosition = .imageOnly; button.isBordered = false
                    button.image = NSImage(systemSymbolName: definition.symbol, accessibilityDescription: command.title)
                        ?? NSImage(systemSymbolName: "square", accessibilityDescription: command.title)
                    button.toolTip = command.title + Self.shortcutLabel(command.shortcut)
                    button.identifier = NSUserInterfaceItemIdentifier("Docklark.Toolbar." + command.rawValue)
                    button.setAccessibilityLabel(command.title)
                    button.handler = { [weak self, item] in
                        guard let self else { return }
                        self.menus.performToolbar(item, scope: self.scope); self.refresh()
                    }
                    size(button); commands.append((button, item)); views.append(button)
                case .submenu(let kind):
                    let button = WorkspaceMenuButton(frame: .zero, pullsDown: true)
                    button.contextMenuProvider = bar.contextMenuProvider
                    button.menu = menus.toolbarMenu(kind, scope: scope, symbol: definition.symbol)
                    button.isBordered = false
                    if let cell = button.cell as? NSPopUpButtonCell {
                        cell.altersStateOfSelectedItem = false; cell.imagePosition = .imageOnly
                    }
                    button.toolTip = kind.title; button.setAccessibilityLabel(kind.title)
                    button.identifier = NSUserInterfaceItemIdentifier("Docklark.Toolbar." + kind.rawValue)
                    size(button, width: 36); views.append(button)
                case .separator: break
                }
            }
        }
        bar.replace(views); pin(bar, to: self)
        refresh()
    }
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
        for (button, item) in commands {
            button.isEnabled = menus.toolbarEnabled(item, scope: scope)
            button.contentTintColor = item.state == .on ? .controlAccentColor : .labelColor
        }
    }
    func stop() { refreshTimer?.invalidate(); refreshTimer = nil }
}

@MainActor
final class WorkspaceToolbarButton: WorkspaceHoverButton {
    var handler: (() -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); target = self; action = #selector(invoke) }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.makeKeyAndOrderFront(nil); super.mouseDown(with: event) }
    @objc private func invoke() { handler?() }
}

@MainActor
final class WorkspaceMenuButton: NSPopUpButton {
    var contextMenuProvider: (() -> NSMenu)?
    lazy var hoverFeedback = ButtonHoverFeedback(self)
    override func updateTrackingAreas() { super.updateTrackingAreas(); hoverFeedback.updateTracking() }
    override func mouseEntered(with event: NSEvent) { hoverFeedback.setHovered(true) }
    override func mouseExited(with event: NSEvent) { hoverFeedback.setHovered(false) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); hoverFeedback.refresh() }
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
