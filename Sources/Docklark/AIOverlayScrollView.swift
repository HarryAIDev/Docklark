import AppKit

/// A narrow visual thumb with the native drag target, range and accessibility.
/// Override part drawing so AppKit retains overlay fading and mouse tracking.
@MainActor
final class AIThinScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }
    var visibleKnobRect: NSRect {
        let knob = rect(for: .knob)
        // Overlay parts have their own clipping bounds; stay inside the native
        // knob instead of aligning against the wider mouse-tracking frame.
        if bounds.height >= bounds.width { return NSRect(x: knob.midX - 1.5, y: knob.minY, width: 3, height: knob.height) }
        return NSRect(x: knob.minX, y: knob.midY - 1.5, width: knob.width, height: 3)
    }
    override func drawKnob() {
        guard !visibleKnobRect.isEmpty else { return }
        NSColor.secondaryLabelColor.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: visibleKnobRect, xRadius: 1.5, yRadius: 1.5).fill()
    }
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
    override func mouseDown(with event: NSEvent) {
        var parent = superview
        var owner: AIConversationScrollView?
        while let view = parent {
            if let conversation = view as? AIConversationScrollView { owner = conversation; conversation.beginUserNavigation(); break }
            parent = view.superview
        }
        super.mouseDown(with: event)
        owner?.endUserNavigation()
    }
}

@MainActor
class AIOverlayScrollView: NSScrollView {
    // A device/preferences change must not insert a legacy gutter and rewrap
    // the live answer. Its width stays constant when the thumb appears.
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = .overlay }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        verticalScroller = AIThinScroller(); horizontalScroller = AIThinScroller()
        verticalScroller?.controlSize = .mini; horizontalScroller?.controlSize = .mini
        hasVerticalScroller = false; hasHorizontalScroller = false
        scrollerStyle = .overlay; autohidesScrollers = true; drawsBackground = false
        automaticallyAdjustsContentInsets = false
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("Use init") }
}
