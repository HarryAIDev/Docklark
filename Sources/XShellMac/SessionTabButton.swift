import AppKit
import SessionCore

@MainActor
final class WorkspaceTabAppearance {
    static let defaultRGB: UInt32 = 0xD9D9D9
    var colorOverride: UInt32?
    var connectionColor: UInt32?
    var color: UInt32? { colorOverride ?? connectionColor }
}

@MainActor
final class SessionTabButton: NSView {
    let sessionID: UUID
    weak var pane: SessionPaneController?
    let closeButton: NSButton
    private let selectButton = SessionTabSelectionButton()
    private let font = NSFont.systemFont(ofSize: 12)
    private(set) var attributedTitle = NSAttributedString()
    let selected: Bool
    private let colorRGB: UInt32?
    private(set) var fillColor = NSColor.clear
    private let fullTitle: String
    private let showsStatus: Bool
    private let statusColor: NSColor
    init(tab: WorkspaceTabContent, index: Int, selected: Bool, pane: SessionPaneController) {
        sessionID = tab.id; self.pane = pane; self.selected = selected; colorRGB = tab.appearance.color
        let preferences = pane.workspace?.viewPreferences ?? .shared
        showsStatus = preferences.shows(.status)
        statusColor = selected ? .systemGreen : .secondaryLabelColor
        let name = tab.session?.tabTitle(showTerminalTitle: preferences.shows(.terminalTitle)) ?? L10n.text("common.new_tab")
        fullTitle = [showsStatus ? (tab.session?.state.indicator ?? "○") : nil,
                     preferences.shows(.numbers) ? String(index + 1) : nil,
                     tab.isLocked ? "🔒" : nil, name].compactMap { $0 }.joined(separator: " ")
        closeButton = ActionButton("×") { [weak workspace = pane.workspace, id = tab.id] in workspace?.closeTab(id) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        selectButton.tab = self; selectButton.title = ""; selectButton.isBordered = false; selectButton.setButtonType(.toggle)
        selectButton.state = selected ? .on : .off; selectButton.target = self; selectButton.action = #selector(selectTab)
        selectButton.setAccessibilityLabel(fullTitle)
        selectButton.translatesAutoresizingMaskIntoConstraints = false; addSubview(selectButton)
        closeButton.isBordered = false; closeButton.font = .systemFont(ofSize: 18)
        closeButton.isEnabled = !tab.isLocked
        closeButton.toolTip = L10n.text("session_tab_button.close_this_tab"); closeButton.setAccessibilityLabel(L10n.text("session_tab_button.close", "\(tab.session?.displayName ?? L10n.text("common.new_tab"))"))
        closeButton.translatesAutoresizingMaskIntoConstraints = false; addSubview(closeButton)
        let measured = (fullTitle as NSString).size(withAttributes: [.font: font]).width
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: min(260, max(108, ceil(measured) + 44))),
            heightAnchor.constraint(equalToConstant: 28),
            selectButton.leadingAnchor.constraint(equalTo: leadingAnchor), selectButton.topAnchor.constraint(equalTo: topAnchor),
            selectButton.bottomAnchor.constraint(equalTo: bottomAnchor), selectButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22), closeButton.heightAnchor.constraint(equalToConstant: 22)
        ])
        toolTip = L10n.text("session_tab_button.n_ndrag_to_reorder_split_or_move_to_a", "\(tab.session?.displayName ?? L10n.text("common.new_tab"))", "\(tab.session?.endpointLabel ?? L10n.text("common.quick_connect"))")
        selectButton.toolTip = toolTip; updateColors()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColors() }
    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let normal = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .gray
            let chosen = SearchColorSettings.color(colorRGB ?? WorkspaceTabAppearance.defaultRGB)
            fillColor = selected ? chosen : (colorRGB == nil ? normal : normal.blended(withFraction: 0.2, of: chosen) ?? normal)
            let foreground = SearchColorSettings.color(RGBColor.contrastingForeground(fillColor.rgbValue ?? 0))
            let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingMiddle
            let text = NSMutableAttributedString(string: fullTitle, attributes: [.font: font, .foregroundColor: foreground, .paragraphStyle: paragraph])
            if showsStatus { text.addAttribute(.foregroundColor, value: statusColor, range: NSRange(location: 0, length: 1)) }
            attributedTitle = text; closeButton.contentTintColor = foreground
        }
        needsDisplay = true
        superview?.needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let shape = selected ? Self.connectedShape(in: bounds) : NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: 6, yRadius: 6)
        fillColor.setFill(); shape.fill()
        if window?.firstResponder === selectButton { NSColor.keyboardFocusIndicatorColor.setStroke(); shape.lineWidth = 2; shape.stroke() }
        attributedTitle.draw(in: NSRect(x: 9, y: (bounds.height - 16) / 2, width: max(0, bounds.width - 39), height: 16))
    }
    static func connectedShape(in bounds: NSRect) -> NSBezierPath {
        let rect = NSRect(x: bounds.minX + 0.5, y: bounds.minY, width: bounds.width - 1, height: bounds.height - 1)
        let radius: CGFloat = 6, curve = radius * 0.55228475
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX, y: rect.minY))
        path.line(to: NSPoint(x: rect.minX, y: rect.maxY - radius))
        path.curve(to: NSPoint(x: rect.minX + radius, y: rect.maxY),
                   controlPoint1: NSPoint(x: rect.minX, y: rect.maxY - radius + curve),
                   controlPoint2: NSPoint(x: rect.minX + radius - curve, y: rect.maxY))
        path.line(to: NSPoint(x: rect.maxX - radius, y: rect.maxY))
        path.curve(to: NSPoint(x: rect.maxX, y: rect.maxY - radius),
                   controlPoint1: NSPoint(x: rect.maxX - radius + curve, y: rect.maxY),
                   controlPoint2: NSPoint(x: rect.maxX, y: rect.maxY - radius + curve))
        path.line(to: NSPoint(x: rect.maxX, y: rect.minY)); path.close()
        return path
    }
    @objc private func selectTab() { pane?.workspace?.select(sessionID) }
    override func rightMouseDown(with event: NSEvent) { showContextMenu(event) }
    private func showContextMenu(_ event: NSEvent) { NSMenu.popUpContextMenu(makeContextMenu(), with: event, for: self) }
    func makeContextMenu() -> NSMenu {
        guard let workspace = pane?.workspace else { return NSMenu() }
        return WorkspaceTabMenus.make(workspace: workspace, id: sessionID, colors: makeColorMenu())
    }
    func makeColorMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.text("common.tab_color")); menu.autoenablesItems = false
        let presets: [(String, UInt32)] = [(L10n.text("session_tab_button.light_gray"), 0xD9D9D9), (L10n.text("common.red"), 0xE57373), (L10n.text("session_tab_button.orange"), 0xFFB74D), (L10n.text("common.yellow"), 0xFFF176),
                                           (L10n.text("common.green"), 0x81C784), (L10n.text("common.cyan"), 0x4DD0E1), (L10n.text("common.blue"), 0x64B5F6), (L10n.text("session_tab_button.purple"), 0xBA68C8)]
        let workspace = pane?.workspace, id = sessionID
        for (name, rgb) in presets {
            let item = ActionMenuItem(name) { [weak workspace] in workspace?.setTabColor(rgb, for: id) }
            item.state = colorRGB == rgb ? .on : .off
            item.image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
                SearchColorSettings.color(rgb).setFill(); NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill(); return true
            }
            menu.addItem(item)
        }
        menu.addItem(ActionMenuItem(L10n.text("common.custom_color")) { [weak workspace] in workspace?.chooseTabColor(id) })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(L10n.text("session_tab_button.reset_to_connection_color")) { [weak workspace] in workspace?.setTabColor(nil, for: id) })
        let save = ActionMenuItem(L10n.text("session_tab_button.save_as_connection_color")) { [weak workspace] in _ = workspace?.saveTabColorAsDefault(id) }
        save.isEnabled = workspace?.savedProfile(for: id) != nil; menu.addItem(save)
        return menu
    }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { showContextMenu(event); return }
        guard let source = pane?.workspace, let window else { return }
        let origin = window.convertPoint(toScreen: event.locationInWindow)
        var dragging = false
        let coordinator = SessionMoveCoordinator.shared
        defer { coordinator.clearPreview(); if dragging { NSCursor.pop() } }
        // Native tracking keeps mouse-up and Escape distinguishable; an unaccepted drop is
        // never mistaken for a request to detach. No pasteboard or global event hook is used.
        while true {
            guard let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
                                              until: Date(timeIntervalSinceNow: 0.1), inMode: .eventTracking, dequeue: true) else {
                // Track the delivered gesture rather than global hardware button state;
                // accessibility/remote-control input can have no physical button pressed.
                if source.window?.isVisible != true { return }
                continue
            }
            if next.type == .keyDown {
                if next.keyCode == 53 { return }
                continue
            }
            let point = window.convertPoint(toScreen: next.locationInWindow)
            if next.type == .leftMouseDragged {
                if !dragging, hypot(point.x - origin.x, point.y - origin.y) >= 5 {
                    guard source.canMove(sessionID) else { return }
                    dragging = true; NSCursor.closedHand.push()
                }
                if dragging { coordinator.updatePreview(sessionID, from: source, at: point) }
            } else {
                if dragging { coordinator.finishDrag(sessionID, from: source, at: point, cancelled: false) }
                else { activate(clickCount: event.clickCount) }
                return
            }
        }
    }
    func activate(clickCount: Int) {
        if clickCount == 2 { _ = pane?.workspace?.duplicateTab(sessionID) }
        else { selectTab() }
    }
}

/// Draw the selected tab's feet in the row, so the tab's hit target and width
/// stay unchanged and the scroll view clips the complete connected silhouette.
@MainActor
final class SessionTabRow: NSStackView {
    override func layout() { super.layout(); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let tab = arrangedSubviews.compactMap({ $0 as? SessionTabButton }).first(where: \.selected) else { return }
        let rect = tab.convert(tab.bounds, to: self)
        let left = rect.minX + 0.5, right = rect.maxX - 0.5, bottom = rect.minY
        let radius: CGFloat = 4, curve = radius * 0.55228475
        let feet = NSBezierPath()
        feet.move(to: NSPoint(x: left - radius, y: bottom))
        feet.curve(to: NSPoint(x: left, y: bottom + radius),
                   controlPoint1: NSPoint(x: left - radius + curve, y: bottom),
                   controlPoint2: NSPoint(x: left, y: bottom + radius - curve))
        feet.line(to: NSPoint(x: left, y: bottom)); feet.close()
        feet.move(to: NSPoint(x: right, y: bottom + radius))
        feet.curve(to: NSPoint(x: right + radius, y: bottom),
                   controlPoint1: NSPoint(x: right, y: bottom + radius - curve),
                   controlPoint2: NSPoint(x: right + radius - curve, y: bottom))
        feet.line(to: NSPoint(x: right, y: bottom)); feet.close()
        tab.fillColor.setFill(); feet.fill()
    }
}

/// Keep selection and close as separate native accessibility actions inside one
/// drawn tab. Nesting a close button inside an NSButton hides one of the actions.
@MainActor
private final class SessionTabSelectionButton: NSButton {
    weak var tab: SessionTabButton?
    override func draw(_ dirtyRect: NSRect) {}
    override func mouseDown(with event: NSEvent) { tab?.mouseDown(with: event) }
    override func rightMouseDown(with event: NSEvent) { tab?.rightMouseDown(with: event) }
    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder(); tab?.needsDisplay = true; return result
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder(); tab?.needsDisplay = true; return result
    }
}
