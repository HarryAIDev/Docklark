import AppKit

/// Keeps a row's controls usable without making their width the window's minimum.
@MainActor
final class HorizontalOverflowView: NSScrollView {
    let content: NSView
    private let minimumWidth: NSLayoutConstraint
    private var rowHeight: NSLayoutConstraint?
    func resizeHeight(_ height: CGFloat) { rowHeight?.constant = height }
    var minimumContentWidth: CGFloat {
        get { minimumWidth.constant }
        set { if minimumWidth.constant != newValue { minimumWidth.constant = newValue; needsLayout = true } }
    }
    var canScrollHorizontally: Bool { content.bounds.width > contentView.bounds.width + 0.5 }
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = .overlay }
    }
    init(content: NSView, height: CGFloat, minimumWidth: CGFloat = 0) {
        self.content = content
        self.minimumWidth = content.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumWidth)
        super.init(frame: .zero)
        drawsBackground = false; borderType = .noBorder; scrollerStyle = .overlay
        hasHorizontalScroller = true; hasVerticalScroller = false; autohidesScrollers = true
        translatesAutoresizingMaskIntoConstraints = false; content.translatesAutoresizingMaskIntoConstraints = false
        documentView = content
        rowHeight = heightAnchor.constraint(equalToConstant: height)
        let fit = content.widthAnchor.constraint(equalTo: contentView.widthAnchor)
        fit.priority = .defaultLow
        NSLayoutConstraint.activate([
            rowHeight!, self.minimumWidth, fit,
            content.widthAnchor.constraint(greaterThanOrEqualTo: contentView.widthAnchor),
            content.heightAnchor.constraint(equalTo: contentView.heightAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("Use init(content:height:)") }
    override func scrollWheel(with event: NSEvent) {
        scrollHorizontally(by: Self.delta(for: event))
    }
    private static func delta(for event: NSEvent) -> CGFloat {
        let delta = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        return -delta * (event.hasPreciseScrollingDeltas ? 1 : 12)
    }
    func canScroll(with event: NSEvent) -> Bool {
        let delta = Self.delta(for: event)
        return delta < 0 ? contentView.bounds.minX > 0.5 : delta > 0 && contentView.bounds.maxX < content.bounds.width - 0.5
    }
    func scrollHorizontally(by delta: CGFloat) {
        guard delta.isFinite else { return }
        let maximum = max(0, content.bounds.width - contentView.bounds.width)
        contentView.scroll(to: NSPoint(x: min(maximum, max(0, contentView.bounds.minX + delta)), y: 0))
        reflectScrolledClipView(contentView)
    }
    override func layout() { super.layout(); scrollHorizontally(by: 0) }
    static func reveal(_ responder: NSResponder?) {
        let editor = responder as? NSTextView
        guard let view = editor?.isFieldEditor == true ? editor?.delegate as? NSView : responder as? NSView else { return }
        var ancestor = view.superview
        while let current = ancestor {
            if let overflow = current as? HorizontalOverflowView {
                overflow.content.scrollToVisible(overflow.content.convert(view.bounds, from: view))
            }
            ancestor = current.superview
        }
    }
}
