import AppKit

/// Tool pages opt in without changing shortcut-bar tracking or command routing.
@MainActor
enum ToolButtonAppearance {
    static func prepare(_ view: NSView & WorkspaceHoverTarget) {
        view.hoverFeedback.onStyleChanged = { [weak view] _ in view?.needsDisplay = true }
        view.hoverFeedback.enabled = true
    }

    static func drawHover(on control: NSControl, hovered: Bool) {
        guard control.isEnabled, hovered else { return }
        let path = NSBezierPath(roundedRect: control.bounds, xRadius: 5, yRadius: 5)
        // Match the workspace's neutral hover instead of introducing a second accent treatment.
        NSColor.labelColor.withAlphaComponent(0.13).setFill()
        path.fill()
    }
}

@MainActor
class ToolActionButton: ActionButton {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ToolButtonAppearance.prepare(self)
    }
    override func draw(_ dirtyRect: NSRect) {
        // Paint the bezel once: a native bevel plus an inset overlay leaves a visible outer ring.
        let active = isEnabled && (hoverFeedback.isHovered || isHighlighted)
        NSColor.labelColor.withAlphaComponent(isEnabled ? (active ? 0.20 : 0.08) : 0.04).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        cell?.drawInterior(withFrame: bounds, in: self)
    }
}

@MainActor
class ToolHoverButton: WorkspaceHoverButton {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ToolButtonAppearance.prepare(self)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ToolButtonAppearance.drawHover(on: self, hovered: hoverFeedback.isHovered)
    }
}

@MainActor
final class ToolPopUpButton: WorkspaceHoverPopUpButton {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ToolButtonAppearance.prepare(self)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ToolButtonAppearance.drawHover(on: self, hovered: hoverFeedback.isHovered)
    }
}

@MainActor
class ToolSegmentedControl: NSSegmentedControl, WorkspaceHoverTarget {
    lazy var hoverFeedback = ButtonHoverFeedback(self)
    override var isEnabled: Bool { didSet { hoverFeedback.refresh() } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ToolButtonAppearance.prepare(self)
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        hoverFeedback.setHovered(false, animated: false)
        super.viewWillMove(toWindow: newWindow)
    }
    override func updateTrackingAreas() { super.updateTrackingAreas(); hoverFeedback.updateTracking() }
    override func mouseEntered(with event: NSEvent) { hoverFeedback.pointerChanged(inside: true) }
    override func mouseExited(with event: NSEvent) { hoverFeedback.pointerChanged(inside: false) }
    override func viewDidHide() { super.viewDidHide(); hoverFeedback.setHovered(false, animated: false) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); hoverFeedback.refresh() }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ToolButtonAppearance.drawHover(on: self, hovered: hoverFeedback.isHovered)
    }
}

@MainActor
final class ToolNavigationButton: ToolActionButton {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Keep keyboard focus visible through the title underline, without a system-blue ring.
        focusRingType = .none
    }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        needsDisplay = true
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        needsDisplay = true
        return resigned
    }
    var isCurrentPage = false {
        didSet {
            setAccessibilityValue(isCurrentPage ? toolText("已选择", "Selected") : "")
            needsDisplay = true
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        let hovered = isEnabled && hoverFeedback.isHovered
        let path = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
        if isCurrentPage || hovered {
            NSColor.labelColor.withAlphaComponent(isCurrentPage ? 0.18 : 0.13).setFill()
            path.fill()
        }
        if isCurrentPage {
            NSColor.labelColor.withAlphaComponent(0.7).setFill()
            NSBezierPath(roundedRect: NSRect(x: 5, y: bounds.midY - 8, width: 3, height: 16), xRadius: 1.5, yRadius: 1.5).fill()
        }
        let font = NSFont.systemFont(ofSize: 13, weight: isCurrentPage ? .semibold : .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor,
            .paragraphStyle: paragraph,
        ]
        if window?.firstResponder === self { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        let width = max(0, bounds.width - 26)
        let height = (title as NSString).boundingRect(
            with: NSSize(width: width, height: bounds.height), options: [.usesLineFragmentOrigin], attributes: attributes).height
        (title as NSString).draw(
            in: NSRect(x: 16, y: (bounds.height - height) / 2, width: width, height: height), withAttributes: attributes)
    }
}
