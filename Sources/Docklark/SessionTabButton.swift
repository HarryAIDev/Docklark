import AppKit
import SessionCore

@MainActor
final class WorkspaceTabAppearance {
    static let defaultRGB: UInt32 = 0xD9D9D9
    var colorOverride: UInt32?
    var connectionColor: UInt32?
    var folderColor: UInt32?
    var color: UInt32? { colorOverride ?? connectionColor ?? folderColor }
}

@MainActor
final class SessionTabButton: NSView, WorkspaceHoverTarget, HoverTooltipTarget {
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
    private let baseToolTip: String
    private var titleWidth: CGFloat = 0
    private var tabWidthConstraint: NSLayoutConstraint!
    private(set) var hasUnreadOutput = false
    private var hasBell = false
    private(set) var codexTask: String?
    private var controlAgent: String?
    private var controlBadge: NSAttributedString?
    private var badgeInset: CGFloat { controlBadge.map { ceil($0.size().width) + 13 } ?? 0 }
    private(set) var commandTarget = CommandTargetHighlight()
    private let bellImage = NSImage(systemSymbolName: "bell.fill", accessibilityDescription: L10n.text("terminal_improvements.bell"))?
        .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
    private let unreadImage = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: L10n.text("activity.unread"))?
        .withSymbolConfiguration(.init(paletteColors: [.black, .systemOrange]))
    private let showsStatus: Bool
    private let statusColor: NSColor
    lazy var hoverFeedback = ButtonHoverFeedback(self)
    lazy var tooltipFeedback = HoverTooltipFeedback(self)
    override var toolTip: String? {
        get { tooltipFeedback.text }
        set { super.toolTip = nil; tooltipFeedback.text = newValue }
    }
    private var isHovered = false
    init(tab: WorkspaceTabContent, index: Int, selected: Bool, pane: SessionPaneController) {
        sessionID = tab.id; self.pane = pane; self.selected = selected; colorRGB = tab.appearance.color
        let preferences = pane.workspace?.viewPreferences ?? .shared
        showsStatus = preferences.shows(.status)
        let status = Self.status(for: tab.session?.state ?? .idle)
        statusColor = status.color
        let displayName = tab.session?.displayName ?? tab.home?.tabTitle ?? L10n.text("common.new_tab")
        let name = tab.session?.tabTitle(showTerminalTitle: preferences.shows(.terminalTitle)) ?? displayName
        let pendingEndpoint: String? = tab.home?.restoredProfileID.flatMap { id in
            guard let profile = pane.workspace?.store.value.connections.first(where: { $0.id == id }) else { return nil }
            return try? profile.configuration().endpointLabel
        }
        fullTitle = [showsStatus ? status.symbol : nil,
                     preferences.shows(.numbers) ? String(index + 1) : nil,
                     tab.isLocked ? "🔒" : nil, name].compactMap { $0 }.joined(separator: " ")
        let profile = tab.session.map { session in pane.workspace?.store.value.connections.first(where: { $0.id == session.profile.id }) ?? session.profile }
        baseToolTip = L10n.text("session_tab_button.n_ndrag_to_reorder_split_or_move_to_a", displayName, tab.session?.endpointLabel ?? pendingEndpoint ?? L10n.text("common.quick_connect")) +
            (profile.map { "\n" + L10n.text("common.folder") + "：" + ConnectionFolder.displayPath($0.group) } ?? "")
        closeButton = ActionButton("×") { [weak workspace = pane.workspace, id = tab.id] in workspace?.closeTab(id) }
        super.init(frame: .zero)
        hoverFeedback.onStyleChanged = { [weak self] active in
            guard let self, self.isHovered != active else { return }
            self.isHovered = active; self.updateColors()
        }
        hoverFeedback.enabled = !selected
        translatesAutoresizingMaskIntoConstraints = false
        selectButton.tab = self; selectButton.title = ""; selectButton.isBordered = false; selectButton.setButtonType(.toggle)
        selectButton.state = selected ? .on : .off; selectButton.target = self; selectButton.action = #selector(selectTab)
        selectButton.setAccessibilityLabel(fullTitle)
        selectButton.translatesAutoresizingMaskIntoConstraints = false; addSubview(selectButton)
        closeButton.isBordered = false; closeButton.font = .systemFont(ofSize: 18)
        closeButton.isEnabled = !tab.isLocked
        closeButton.toolTip = L10n.text("session_tab_button.close_this_tab"); closeButton.setAccessibilityLabel(L10n.text("session_tab_button.close", displayName))
        closeButton.translatesAutoresizingMaskIntoConstraints = false; addSubview(closeButton)
        let measured = (fullTitle as NSString).size(withAttributes: [.font: font]).width
        titleWidth = ceil(measured) + 44
        tabWidthConstraint = widthAnchor.constraint(equalToConstant: min(260, max(108, titleWidth)))
        NSLayoutConstraint.activate([
            tabWidthConstraint,
            heightAnchor.constraint(equalToConstant: 28),
            selectButton.leadingAnchor.constraint(equalTo: leadingAnchor), selectButton.topAnchor.constraint(equalTo: topAnchor),
            selectButton.bottomAnchor.constraint(equalTo: bottomAnchor), selectButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22), closeButton.heightAnchor.constraint(equalToConstant: 22)
        ])
        toolTip = baseToolTip
        selectButton.setAccessibilityHelp(toolTip); updateColors(); updateUnreadIndicator(); updateCodexControl()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override func updateTrackingAreas() { super.updateTrackingAreas(); hoverFeedback.updateTracking(); tooltipFeedback.updateTracking() }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        tooltipFeedback.invalidate(); hoverFeedback.setHovered(false, animated: false); super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tooltipFeedback.updateTracking() }
    override func viewWillMove(toSuperview newSuperview: NSView?) { tooltipFeedback.invalidate(); super.viewWillMove(toSuperview: newSuperview) }
    override func viewDidHide() { super.viewDidHide(); tooltipFeedback.invalidate(); hoverFeedback.setHovered(false, animated: false) }
    override func mouseEntered(with event: NSEvent) { hoverFeedback.pointerChanged(inside: true) }
    override func mouseExited(with event: NSEvent) { hoverFeedback.pointerChanged(inside: false) }
    private static func status(for state: TerminalSessionState) -> (symbol: String, color: NSColor) {
        switch state {
        case .connected: ("●", .systemGreen)
        case .local, .localFailed, .closed, .disconnected: ("●", .systemRed)
        case .connecting, .switching, .closing: ("◐", .systemOrange)
        case .idle: ("○", .secondaryLabelColor)
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColors(); tooltipFeedback.invalidate() }
    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let normal = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .gray
            let chosen = SearchColorSettings.color(colorRGB ?? WorkspaceTabAppearance.defaultRGB)
            fillColor = selected ? chosen : (colorRGB == nil ? normal : normal.blended(withFraction: 0.2, of: chosen) ?? normal)
            if !selected && isHovered { fillColor = fillColor.blended(withFraction: 0.13, of: .labelColor) ?? fillColor }
            let foreground = SearchColorSettings.color(RGBColor.contrastingForeground(fillColor.rgbValue ?? 0))
            let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingMiddle
            let text = NSMutableAttributedString(string: fullTitle, attributes: [.font: font, .foregroundColor: foreground, .paragraphStyle: paragraph])
            if showsStatus { text.addAttribute(.foregroundColor, value: statusColor, range: NSRange(location: 0, length: 1)) }
            attributedTitle = text; closeButton.contentTintColor = foreground
        }
        invalidateAppearance()
    }
    override func draw(_ dirtyRect: NSRect) {
        // The row fills the selected silhouette, including its flared corners,
        // in one pass. Separate fills leave an antialiased seam at the joins.
        if !selected {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: 6, yRadius: 6)
            fillColor.setFill(); shape.fill()
            if hasKeyboardFocus { NSColor.keyboardFocusIndicatorColor.setStroke(); shape.lineWidth = 2; shape.stroke() }
        }
        if commandTarget.isTarget {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5)
            NSColor.windowBackgroundColor.setStroke(); shape.lineWidth = 4; shape.stroke()
            (commandTarget.isBlocked ? NSColor.systemOrange : NSColor.controlAccentColor).setStroke()
            shape.lineWidth = commandTarget.isPrimary ? 2 : 1
            if !commandTarget.isPrimary { shape.setLineDash([3, 3], count: 2, phase: 0) }
            shape.stroke()
            let symbol = commandTarget.isPrimary ? "paperplane.fill" : "paperplane"
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: commandTarget.description)?
                .withSymbolConfiguration(.init(paletteColors: [SearchColorSettings.color(RGBColor.contrastingForeground(fillColor.rgbValue ?? 0))]))
            image?.draw(in: NSRect(x: 8, y: (bounds.height - 12) / 2, width: 12, height: 12))
        }
        let targetInset: CGFloat = commandTarget.isTarget ? 17 : 0
        if let label = controlBadge {
            let rect = NSRect(x: 8 + targetInset, y: (bounds.height - 16) / 2, width: badgeInset - 5, height: 16)
            NSColor(srgbRed: 0.35, green: 0.20, blue: 0.56, alpha: 1).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
            label.draw(at: NSPoint(x: rect.midX - label.size().width / 2, y: rect.midY - label.size().height / 2))
        }
        attributedTitle.draw(in: NSRect(x: 9 + targetInset + badgeInset, y: (bounds.height - 16) / 2, width: max(0, bounds.width - 39 - targetInset - badgeInset - (hasUnreadOutput ? 18 : 0)), height: 16))
        if hasUnreadOutput {
            (hasBell ? bellImage : unreadImage)?.draw(in: NSRect(x: bounds.width - 43, y: (bounds.height - 14) / 2, width: 14, height: 14))
        }
    }
    func updateUnreadIndicator() {
        let unread = pane?.workspace?.session(sessionID)?.activity.state.hasUnreadOutput == true
        let bell = pane?.workspace?.session(sessionID)?.activity.hasBell == true
        guard hasUnreadOutput != unread || hasBell != bell else { return }
        hasBell = bell
        hasUnreadOutput = unread
        updateBadgeLayout()
    }
    func updateCommandTarget(_ value: CommandTargetHighlight) {
        guard value != commandTarget else { return }
        commandTarget = value
        updateBadgeLayout()
    }
    func updateCodexControl() {
        let lease = pane?.workspace?.session(sessionID)?.codexLease
        guard lease?.task != codexTask || lease?.agent != controlAgent else { return }
        codexTask = lease?.task
        controlAgent = lease?.agent
        controlBadge = controlAgent.map {
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white]
            let label = NSAttributedString(string: $0, attributes: attributes)
            return label.size().width <= 88 ? label : NSAttributedString(string: "AI", attributes: attributes)
        }
        updateBadgeLayout()
    }
    private func updateBadgeLayout() {
        let controlWidth = badgeInset + (controlBadge != nil && hasUnreadOutput ? 18 : 0)
        tabWidthConstraint.constant = min(260, max(108, titleWidth + (commandTarget.isTarget ? 17 : 0) + controlWidth))
        updateTargetAccessibility(); invalidateAppearance()
    }
    private func updateTargetAccessibility() {
        let unread = hasUnreadOutput ? L10n.text(hasBell ? "terminal_improvements.bell" : "activity.unread") : ""
        let control = controlAgent.map {
            toolText("\($0) 控制中 · ", "\($0) controlling · ") + (codexTask ?? "")
        } ?? ""
        let details = [control, unread, commandTarget.description].filter { !$0.isEmpty }.joined(separator: "\n")
        toolTip = baseToolTip + (details.isEmpty ? "" : "\n" + details)
        selectButton.setAccessibilityHelp(toolTip)
        selectButton.setAccessibilityLabel(fullTitle + (details.isEmpty ? "" : " · " + details))
    }
    fileprivate var hasKeyboardFocus: Bool { window?.firstResponder === selectButton }
    fileprivate func invalidateAppearance() {
        needsDisplay = true
        superview?.needsDisplay = true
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
        HoverTooltipController.shared.dismiss()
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

/// Draw the entire selected silhouette in the row, so the flared corners and
/// body share a single edge while the tab's hit target and width stay unchanged.
@MainActor
final class SessionTabRow: NSStackView {
    override func layout() { super.layout(); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let tab = arrangedSubviews.compactMap({ $0 as? SessionTabButton }).first(where: \.selected) else { return }
        let shape = Self.connectedShape(in: tab.convert(tab.bounds, to: self))
        tab.fillColor.setFill(); shape.fill()
        if tab.hasKeyboardFocus { NSColor.keyboardFocusIndicatorColor.setStroke(); shape.lineWidth = 2; shape.stroke() }
    }
    private static func connectedShape(in bounds: NSRect) -> NSBezierPath {
        let left = bounds.minX + 0.5, right = bounds.maxX - 0.5
        let bottom = bounds.minY, top = bounds.maxY - 1
        let radius: CGFloat = 6, kappa: CGFloat = 0.55228475
        // Keep the flare within the existing tab spacing. A taller elliptical
        // turn eases out of the vertical edge and meets the accent line tangentially.
        let flareWidth: CGFloat = 4, flareHeight: CGFloat = 6
        let path = NSBezierPath()
        path.move(to: NSPoint(x: left - flareWidth, y: bottom))
        path.curve(to: NSPoint(x: left, y: bottom + flareHeight),
                   controlPoint1: NSPoint(x: left - flareWidth + flareWidth * kappa, y: bottom),
                   controlPoint2: NSPoint(x: left, y: bottom + flareHeight - flareHeight * kappa))
        path.line(to: NSPoint(x: left, y: top - radius))
        path.curve(to: NSPoint(x: left + radius, y: top),
                   controlPoint1: NSPoint(x: left, y: top - radius + radius * kappa),
                   controlPoint2: NSPoint(x: left + radius - radius * kappa, y: top))
        path.line(to: NSPoint(x: right - radius, y: top))
        path.curve(to: NSPoint(x: right, y: top - radius),
                   controlPoint1: NSPoint(x: right - radius + radius * kappa, y: top),
                   controlPoint2: NSPoint(x: right, y: top - radius + radius * kappa))
        path.line(to: NSPoint(x: right, y: bottom + flareHeight))
        path.curve(to: NSPoint(x: right + flareWidth, y: bottom),
                   controlPoint1: NSPoint(x: right, y: bottom + flareHeight - flareHeight * kappa),
                   controlPoint2: NSPoint(x: right + flareWidth - flareWidth * kappa, y: bottom))
        path.close()
        return path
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
        let result = super.becomeFirstResponder(); tab?.invalidateAppearance(); return result
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder(); tab?.invalidateAppearance(); return result
    }
}
