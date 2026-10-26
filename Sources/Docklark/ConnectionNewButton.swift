import AppKit
import SessionCore

/// One native bezel with a direct action on the left and an immediate menu on the right.
@MainActor
final class ConnectionNewButton: ToolSegmentedControl {
    let creationMenu = NSMenu()
    private let createConnection: () -> Void
    var showMenu: ((NSMenu, NSView) -> Void)?

    init(createConnection: @escaping () -> Void, createFolder: @escaping () -> Void) {
        self.createConnection = createConnection
        super.init(frame: .zero)
        segmentCount = 2; trackingMode = .momentary; segmentStyle = .rounded
        font = .systemFont(ofSize: 12)
        setLabel(L10n.text("catalog_manager_controller.new"), forSegment: 0)
        setLabel("▾", forSegment: 1); setWidth(24, forSegment: 1)
        setToolTip(L10n.text("common.new_connection"), forSegment: 0)
        setToolTip(L10n.text("connection_editor.new_menu"), forSegment: 1)
        setAccessibilityLabel(L10n.text("catalog_manager_controller.new"))
        identifier = NSUserInterfaceItemIdentifier("Docklark.Connection.New")
        creationMenu.addItem(ActionMenuItem(L10n.text("common.new_connection"), action: createConnection))
        creationMenu.addItem(ActionMenuItem(L10n.text("connection_editor.new_folder"), action: createFolder))
        target = self; action = #selector(activateSegment)
    }
    required init?(coder: NSCoder) { fatalError("Use init(createConnection:createFolder:)") }

    @objc func activateSegment() {
        switch selectedSegment {
        case 0: createConnection()
        case 1:
            if let showMenu { showMenu(creationMenu, self) }
            else { creationMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.minY), in: self) }
        default: break
        }
    }
}
