import AppKit

/// Tool pages opt in without changing shortcut-bar tracking or command routing.
@MainActor
enum ToolButtonAppearance {
    static func prepare(_ view: NSView & WorkspaceHoverTarget) {
        view.hoverFeedback.onStyleChanged = { [weak view] _ in view?.needsDisplay = true }
        view.hoverFeedback.enabled = true
    }

    static func drawHover(on control: NSControl, hovered: Bool, fill: Bool = true) {
        guard control.isEnabled, hovered else { return }
        let path = NSBezierPath(roundedRect: control.bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5)
        if fill {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            path.fill()
        }
        NSColor.controlAccentColor.withAlphaComponent(0.75).setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }
}

@MainActor
class ToolActionButton: ActionButton {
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
    var isCurrentPage = false {
        didSet {
            setAccessibilityValue(isCurrentPage ? toolText("已选择", "Selected") : "")
            needsDisplay = true
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        let hovered = isEnabled && hoverFeedback.isHovered
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
        if isCurrentPage {
            NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.38 : hovered ? 0.30 : 0.22).setFill()
            path.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.65).setStroke()
            path.lineWidth = 1
            path.stroke()
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: 5, y: bounds.midY - 8, width: 3, height: 16), xRadius: 1.5, yRadius: 1.5).fill()
        } else if hovered || isHighlighted {
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.16 : 0.09).setFill()
            path.fill()
        }
        let font = NSFont.systemFont(ofSize: 13, weight: isCurrentPage ? .semibold : .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor,
            .paragraphStyle: paragraph,
        ]
        let width = max(0, bounds.width - 26)
        let height = (title as NSString).boundingRect(
            with: NSSize(width: width, height: bounds.height), options: [.usesLineFragmentOrigin], attributes: attributes).height
        (title as NSString).draw(
            in: NSRect(x: 16, y: (bounds.height - height) / 2, width: width, height: height), withAttributes: attributes)
    }
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 1, dy: 1) }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 6, yRadius: 6).fill()
    }
}
