import AppKit
import SessionCore

@MainActor
final class TabNavigationButton: WorkspaceToolbarButton {
    // SF Symbols have different optical insets; all three hit targets must fit the 30-point strip.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }
}

@MainActor
enum WorkspaceSessionMenu {
    enum Scope { case pane(UUID), window }
    static func make(workspace: SessionWindowController, scope: Scope) -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        let panes: [WorkspacePane]
        let showsEndpoints: Bool
        let selectedID: UUID?
        switch scope {
        case .pane(let id):
            panes = workspace.layout.pane(id).map { [$0] } ?? []; showsEndpoints = false
            selectedID = workspace.layout.pane(id)?.selected
        case .window:
            panes = workspace.layout.panes; showsEndpoints = true; selectedID = workspace.selectedTabID
        }
        var index = 0
        for (paneIndex, pane) in panes.enumerated() {
            if showsEndpoints, panes.count > 1 {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                let heading = NSMenuItem(title: L10n.text("activity.pane_group", String(paneIndex + 1)), action: nil, keyEquivalent: "")
                heading.isEnabled = false; menu.addItem(heading)
            }
            for id in pane.tabs {
                guard let tab = workspace.tab(id) else { continue }
                index += 1
                let name = tab.session?.displayName ?? L10n.text("common.new_tab")
                let endpoint = tab.session?.endpointLabel
                let unread = tab.session?.activity.state.hasUnreadOutput == true
                let title = "\(index)  " + (tab.isLocked ? "🔒 " : "") + name +
                    (showsEndpoints ? endpoint.map { " · " + $0 } ?? "" : "")
                let item = ActionMenuItem(WorkspaceMenuRules.displayTitle(title)) { [weak workspace] in
                    guard let workspace, workspace.acceptsSessionMoves, workspace.tab(id) != nil else { return }
                    workspace.window?.makeKeyAndOrderFront(nil); workspace.select(id)
                }
                item.representedObject = id; item.isEnabled = workspace.acceptsSessionMoves
                item.state = id == selectedID ? .on : .off
                item.toolTip = [name, endpoint, unread ? L10n.text("activity.unread") : nil].compactMap { $0 }.joined(separator: "\n")
                item.setAccessibilityLabel(title + (unread ? " · " + L10n.text("activity.unread") : ""))
                if unread {
                    item.image = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: L10n.text("activity.unread"))?
                        .withSymbolConfiguration(.init(paletteColors: [.black, .systemOrange]))
                    item.image?.isTemplate = false
                    item.image?.size = NSSize(width: 14, height: 14)
                    item.preferredImageVisibility = .visible
                }
                menu.addItem(item)
            }
        }
        return menu
    }
}

/// The traffic indicators and session switcher remain outside the horizontally scrolling metrics.
@MainActor
final class SessionStatusAccessoryView: NSView {
    let sendImage = NSImageView()
    let receiveImage = NSImageView()
    let sessionsButton = WorkspaceToolbarButton(frame: .zero)
    var menuProvider: (() -> NSMenu)?
    private let row = NSStackView()
    private var compactWidth: NSLayoutConstraint!
    private var count = 0
    private var compact = false
    private var traffic: TerminalTrafficPresentation?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.cornerRadius = 6
        sendImage.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil)
        receiveImage.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
        for image in [sendImage, receiveImage] {
            image.widthAnchor.constraint(equalToConstant: 14).isActive = true
            image.heightAnchor.constraint(equalToConstant: 14).isActive = true
        }
        sessionsButton.font = .systemFont(ofSize: 11); sessionsButton.bezelStyle = .rounded
        sessionsButton.heightAnchor.constraint(equalToConstant: 24).isActive = true
        sessionsButton.identifier = NSUserInterfaceItemIdentifier("Docklark.WindowSessions")
        compactWidth = sessionsButton.widthAnchor.constraint(equalToConstant: 26)
        sessionsButton.handler = { [weak self] in
            guard let self, let menu = self.menuProvider?(), self.window != nil else { return }
            let origin = Self.menuOrigin(size: menu.size, bounds: self.sessionsButton.bounds, isFlipped: self.sessionsButton.isFlipped)
            menu.popUp(positioning: nil, at: origin, in: self.sessionsButton)
        }
        row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 4
        row.setContentHuggingPriority(.required, for: .horizontal)
        row.setContentCompressionResistancePriority(.required, for: .horizontal)
        [sendImage, receiveImage, sessionsButton].forEach { row.addArrangedSubview($0) }
        pin(row, to: self, inset: 3)
        updateTraffic(.init()); updateCount(0, unread: 0); updateBackground()
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    /// Keep the menu attached to its button; AppKit handles screen-edge adjustment.
    static func menuOrigin(size: NSSize, bounds: NSRect, isFlipped: Bool) -> NSPoint {
        NSPoint(x: bounds.maxX - size.width,
                y: isFlipped ? bounds.minY - size.height - 4 : bounds.maxY + size.height + 4)
    }
    func setCompact(_ value: Bool) {
        guard value != compact else { return }
        compact = value; compactWidth.isActive = value; updateTitle()
    }
    func updateCount(_ count: Int, unread: Int) {
        self.count = count; updateTitle()
        let help = L10n.text("activity.session_menu_help", String(count), String(unread))
        sessionsButton.toolTip = help; sessionsButton.setAccessibilityLabel(help)
    }
    private func updateTitle() {
        let title = compact ? "▾" : L10n.plural("activity.sessions", count: count) + " ▾"
        if sessionsButton.title != title { sessionsButton.title = title }
    }
    func updateTraffic(_ value: TerminalTrafficPresentation) {
        guard traffic != value else { return }
        traffic = value
        sendImage.contentTintColor = value.isSending ? .systemBlue : .secondaryLabelColor
        receiveImage.contentTintColor = value.isReceiving ? .systemGreen : .secondaryLabelColor
        sendImage.toolTip = L10n.text(value.isSending ? "activity.sending" : "activity.send_idle")
        receiveImage.toolTip = L10n.text(value.isReceiving ? "activity.receiving" : "activity.receive_idle")
        sendImage.setAccessibilityLabel(sendImage.toolTip); receiveImage.setAccessibilityLabel(receiveImage.toolTip)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateBackground() }
    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.8).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        }
        layer?.borderWidth = 0.5
    }
}
