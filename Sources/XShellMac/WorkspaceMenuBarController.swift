import AppKit
import SessionCore

/// A native title-bar accessory sits above favorites without reparenting terminal/PTY views.
/// AppKit handles the titlebar material, light/dark appearance, resizing and full-screen placement.
@MainActor
final class WorkspaceMenuBarController: NSTitlebarAccessoryViewController {
    init(menus: WorkspaceMenuController, workspace: SessionWindowController) {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .bottom; fullScreenMinHeight = 30
        let scope = WorkspaceMenuScope(system: false, owner: workspace)
        let buttons = WorkspaceMenuSection.allCases.map { section -> NSView in
            let button = WorkspaceMenuButton(frame: .zero, pullsDown: true)
            button.menu = menus.makeMenu(section, scope: scope, pullDown: true)
            button.isBordered = false; button.font = .systemFont(ofSize: 13)
            button.setAccessibilityLabel(section.title + "菜单")
            button.identifier = NSUserInterfaceItemIdentifier("Docklark.Menu." + section.rawValue)
            if let cell = button.cell as? NSPopUpButtonCell {
                cell.arrowPosition = .noArrow; cell.altersStateOfSelectedItem = false
            }
            button.widthAnchor.constraint(equalToConstant: section == .tabs ? 76 : 58).isActive = true
            return button
        }
        let row = NSStackView(views: buttons + [NSView()])
        row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 2
        row.edgeInsets = NSEdgeInsets(top: 2, left: 8, bottom: 2, right: 8)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 30))
        root.autoresizingMask = [.width]; root.identifier = NSUserInterfaceItemIdentifier("Docklark.MenuRow")
        view = root; pin(row, to: root)
    }
    required init?(coder: NSCoder) { fatalError("Use init(menus:workspace:)") }
}

@MainActor
final class WorkspaceMenuButton: NSPopUpButton {
    // Mouse menus must preserve the terminal/text-field first responder for Copy/Paste/Undo.
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        super.mouseDown(with: event)
    }
}
