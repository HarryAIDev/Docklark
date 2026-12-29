import AppKit
import SessionCore

enum TerminalSearchPresentation {
    case hidden, inline, detached

    static func shortcut(_ event: NSEvent) -> Self? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers
        guard key?.lowercased() == "f" || event.characters == "\u{06}" else { return nil }
        if flags == .command { return .inline }
        if flags == [.control, .shift] { return .detached }
        return nil
    }
}

enum TerminalSearchAction {
    case present(TerminalSearchPresentation), next, previous, useSelection, close
}

/// A sibling of the terminal container: tab refreshes cannot remove it, and the
/// transparent area never intercepts terminal selection, scrolling or context menus.
@MainActor
final class TerminalSearchOverlayView: NSView {
    private(set) weak var bar: TerminalSearchBarView?
    func install(_ bar: TerminalSearchBarView) {
        self.bar = bar; addSubview(bar); needsLayout = true; layoutSubtreeIfNeeded()
    }
    func removeBar() { if bar?.superview === self { bar?.removeFromSuperview() }; bar = nil }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
    override func layout() {
        super.layout()
        guard let bar, bar.superview === self else { return }
        let width = min(520, max(0, bounds.width - 16)), height = min(36 + bar.extraHeight, bounds.height)
        let top = min(8, max(0, bounds.height - height))
        bar.frame = NSRect(x: max(0, bounds.width - width - 8), y: bounds.height - height - top,
                           width: width, height: height)
    }
}

@MainActor
final class TerminalSearchBarView: NSVisualEffectView {
    var extraHeight: CGFloat = 0 {
        didSet { needsLayout = true; superview?.needsLayout = true }
    }
    let queryHost = NSView()
    let scopeLabel = NSTextField(labelWithString: "")
    let scopeIcon = NSImageView()
    let status = NSTextField(labelWithString: "")
    let previous = ActionButton("") {}
    let next = ActionButton("") {}
    let expand = ActionButton("") {}
    let close = ActionButton("") {}

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("Docklark.Search.Inline")
        material = .popover; blendingMode = .withinWindow; state = .followsWindowActiveState
        wantsLayer = true; layer?.cornerRadius = 8; layer?.borderWidth = 1
        for view in [queryHost, scopeLabel, scopeIcon, status, previous, next, expand, close] { addSubview(view) }
        for field in [scopeLabel, status] {
            field.font = .systemFont(ofSize: 11); field.textColor = .secondaryLabelColor
            field.lineBreakMode = .byTruncatingTail
        }
        status.alignment = .right
        status.identifier = NSUserInterfaceItemIdentifier("Docklark.Search.Status")
        configure(previous, symbol: "chevron.up", key: "terminal_search_controller.previous_match", id: "Previous")
        configure(next, symbol: "chevron.down", key: "terminal_search_controller.next_match", id: "Next")
        configure(expand, symbol: "arrow.up.left.and.arrow.down.right", key: "terminal_search_controller.expand", id: "Expand")
        configure(close, symbol: "xmark", key: "common.close", id: "Close")
        updateAppearance()
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    private func configure(_ button: ActionButton, symbol: String, key: String, id: String) {
        button.isBordered = false; button.bezelStyle = .smallSquare; button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: L10n.text(key))
        button.toolTip = L10n.text(key); button.setAccessibilityLabel(L10n.text(key))
        button.identifier = NSUserInterfaceItemIdentifier("Docklark.Search." + id)
    }
    func updateScope(allTabs: Bool) {
        let title = L10n.text(allTabs ? "terminal_search_controller.all_tabs_in_this_window" : "terminal_search_controller.current_tab")
        scopeLabel.stringValue = L10n.text(allTabs ? "terminal_search_controller.scope_all" : "terminal_search_controller.current_tab")
        scopeIcon.image = NSImage(systemSymbolName: allTabs ? "rectangle.stack" : "rectangle", accessibilityDescription: title)
        scopeLabel.toolTip = title; scopeIcon.toolTip = title
        scopeIcon.setAccessibilityLabel(title); needsLayout = true
    }
    func updateStatus(_ compact: String, detail: String, error: Bool) {
        status.stringValue = compact; status.toolTip = detail; status.setAccessibilityLabel(detail)
        status.textColor = error ? .systemRed : .secondaryLabelColor
        queryHost.toolTip = detail
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateAppearance() }
    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.borderColor = NSColor.separatorColor.cgColor }
    }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsLayout = true }
    override func layout() {
        super.layout()
        // The terminal can be as narrow as 15 columns. Keep its minimum size;
        // Return/Shift-Return remain available when arrow buttons no longer fit.
        let width = bounds.width, height = min(24, bounds.height)
        let topCenter = bounds.height - min(18, bounds.height / 2)
        scopeLabel.isHidden = width < 420
        scopeIcon.isHidden = width >= 420 || width < 180
        status.isHidden = width < 320 || extraHeight > 0
        previous.isHidden = width < 250; next.isHidden = previous.isHidden
        var x = width - 6
        func place(_ view: NSView, width: CGFloat) {
            guard !view.isHidden else { return }
            let controlHeight = view is NSTextField ? min(height, view.intrinsicContentSize.height) : height
            x -= width
            view.frame = NSRect(x: x, y: topCenter - controlHeight / 2, width: width, height: controlHeight)
            x -= 4
        }
        place(close, width: 22); place(expand, width: 22)
        place(next, width: 22); place(previous, width: 22)
        place(status, width: 64)
        place(scopeIcon, width: 16); place(scopeLabel, width: min(78, scopeLabel.intrinsicContentSize.width + 6))
        let hostHeight = min(height + extraHeight, bounds.height)
        queryHost.frame = NSRect(x: 6, y: (bounds.height - hostHeight) / 2, width: max(0, x - 6), height: hostHeight)
    }
}

@MainActor
final class TerminalSearchWindow: NSWindow {
    weak var searchController: TerminalSearchController?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, searchController?.routeShortcut(event, in: self) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if isKeyWindow, searchController?.routeShortcut(event, in: self) == true { return }
        super.sendEvent(event)
    }
}
