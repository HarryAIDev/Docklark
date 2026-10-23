import AppKit
import SessionCore

@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void
    private let actionFile: String
    private let actionLine: UInt
    init(_ title: String, file: String = #fileID, line: UInt = #line, action: @escaping () -> Void) {
        actionFile = file; actionLine = line
        handler = action; super.init(title: title, action: nil, keyEquivalent: "")
        target = self; self.action = #selector(invoke)
    }
    required init(coder: NSCoder) { fatalError("Use init") }
    @objc private func invoke() {
        let trace = RuntimeTrace("ui", "dynamic_menu_action", file: actionFile, line: actionLine)
        handler(); trace.finish("returned")
    }
}

@MainActor
final class ActionButton: WorkspaceHoverButton {
    var handler: (() -> Void)?
    // Opt-in snapshot before AppKit starts mouse tracking, which can run an event loop.
    var prepareInvocation: (() -> (() -> Void))?
    // Only shortcut buttons opt in; all other buttons retain native AppKit tracking.
    var trackDrag: ((NSEvent, () -> Void) -> Void)?
    var shortcutID: UUID?
    private var preparedInvocation: (() -> Void)?
    private let actionFile: String
    private let actionLine: UInt
    init(_ title: String, file: String = #fileID, line: UInt = #line, action: @escaping () -> Void) {
        actionFile = file; actionLine = line
        handler = action
        super.init(frame: .zero)
        hoverFeedback.enabled = false
        self.title = title; bezelStyle = .rounded; target = self; self.action = #selector(invoke)
        font = .systemFont(ofSize: 12)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override func mouseDown(with event: NSEvent) {
        if !event.modifierFlags.contains(.control) { preparedInvocation = prepareInvocation?() }
        defer { preparedInvocation = nil }
        if !event.modifierFlags.contains(.control), isEnabled, let trackDrag {
            HoverTooltipController.shared.dismiss()
            trackDrag(event) { self.invoke() }; return
        }
        super.mouseDown(with: event)
    }
    @objc private func invoke() {
        let trace = RuntimeTrace("ui", "button_action", file: actionFile, line: actionLine)
        let invocation = preparedInvocation ?? prepareInvocation?() ?? handler
        invocation?(); trace.finish(invocation == nil ? "no_handler" : "returned")
    }
}
@MainActor
func message(_ title: String, _ detail: String = "", scrollable: Bool = false, file: String = #fileID, line: UInt = #line) {
    // Dialog titles/details can include server output or credentials. Log the call site only.
    let trace = RuntimeTrace("ui", "message_dialog", file: file, line: line)
    defer { trace.finish("dismissed") }
    let alert = informationAlert(title, detail, scrollable: scrollable)
    alert.addButton(withTitle: L10n.text("common.ok")); alert.runModal()
}
@MainActor
func informationAlert(_ title: String, _ detail: String, scrollable: Bool = false) -> NSAlert {
    let alert = NSAlert(); alert.messageText = title
    if scrollable || detail.count > 1800 {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        text.isEditable = false; text.isRichText = false; text.isSelectable = true
        text.font = .systemFont(ofSize: 12); text.string = detail
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = .width; text.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView(frame: text.frame); scroll.hasVerticalScroller = true; scroll.documentView = text
        alert.accessoryView = scroll
    } else { alert.informativeText = detail }
    return alert
}
@MainActor
func confirm(_ title: String, _ detail: String, accept: String = L10n.text("common.continue"), file: String = #fileID, line: UInt = #line) -> Bool {
    let trace = RuntimeTrace("ui", "confirmation_dialog", file: file, line: line)
    let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
    alert.addButton(withTitle: accept); alert.addButton(withTitle: L10n.text("common.cancel"))
    let accepted = alert.runModal() == .alertFirstButtonReturn
    trace.finish(accepted ? "accepted" : "cancelled")
    return accepted
}
@MainActor
func label(_ text: String, small: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: small ? 11 : 12)
    field.lineBreakMode = .byTruncatingMiddle
    return field
}
@MainActor
func pin(_ child: NSView, to parent: NSView, inset: CGFloat = 0) {
    child.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(child)
    NSLayoutConstraint.activate([
        child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
        child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
        child.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
        child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)
    ])
}
@MainActor
final class HorizontalBar: NSScrollView {
    private var horizontalConstraints: [NSLayoutConstraint] = []
    private var verticalConstraints: [NSLayoutConstraint] = []
    private var itemWidthConstraints: [NSLayoutConstraint] = []
    var isVertical = false {
        didSet {
            guard oldValue != isVertical else { return }
            let items = row.arrangedSubviews.dropLast().map { $0 }
            NSLayoutConstraint.deactivate(isVertical ? horizontalConstraints : verticalConstraints)
            NSLayoutConstraint.activate(isVertical ? verticalConstraints : horizontalConstraints)
            row.orientation = isVertical ? .vertical : .horizontal
            row.alignment = isVertical ? .leading : .centerY
            hasHorizontalScroller = !isVertical; hasVerticalScroller = isVertical
            replace(items); layoutSubtreeIfNeeded()
            contentView.scroll(to: NSPoint(x: 0, y: isVertical && !row.isFlipped ? max(0, row.bounds.height - contentView.bounds.height) : 0))
        }
    }
    var workspaceBackgroundOpacity: CGFloat? {
        didSet { if workspaceBackgroundOpacity != oldValue { needsDisplay = true } }
    }
    override func draw(_ dirtyRect: NSRect) {
        if let alpha = workspaceBackgroundOpacity {
            NSColor.windowBackgroundColor.withAlphaComponent(alpha).setFill()
            bounds.fill()
        }
        super.draw(dirtyRect)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    let row: NSStackView
    var onViewportChanged: (() -> Void)?
    var contextMenuProvider: (() -> NSMenu)?
    var scrollsVerticallyToHorizontally = false
    var coordinatesButtonHover = false {
        didSet {
            updateHoverObservation()
            if coordinatesButtonHover { reconcileButtonHover() } else { clearButtonHover() }
        }
    }
    // Tests supply a stationary pointer without moving the user's real mouse.
    var hoverLocation: (NSWindow) -> NSPoint = { $0.mouseLocationOutsideOfEventStream }
    private let overlayScrolling: Bool
    // AppKit reapplies device-specific styles after attachment or input changes.
    // Compact tabs opt out so a legacy scroller cannot take their content height.
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = overlayScrolling ? .overlay : newValue }
    }
    init(height: CGFloat = 32, overlayScrolling: Bool = false, row: NSStackView = NSStackView()) {
        self.overlayScrolling = overlayScrolling; self.row = row
        super.init(frame: .zero)
        if overlayScrolling { scrollerStyle = .overlay }
        drawsBackground = false; hasHorizontalScroller = true; hasVerticalScroller = false
        autohidesScrollers = true; borderType = .noBorder
        row.orientation = .horizontal; row.spacing = 4; row.alignment = .centerY
        // The default gravity-area distribution spreads tab groups across the whole
        // viewport. Keep items adjacent and let only the final spacer consume slack.
        row.distribution = .fill
        row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        documentView = row
        translatesAutoresizingMaskIntoConstraints = false
        horizontalConstraints = [heightAnchor.constraint(equalToConstant: height),
            row.heightAnchor.constraint(equalTo: contentView.heightAnchor),
            row.widthAnchor.constraint(greaterThanOrEqualTo: contentView.widthAnchor)]
        verticalConstraints = [row.widthAnchor.constraint(equalTo: contentView.widthAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualTo: contentView.heightAnchor)]
        NSLayoutConstraint.activate(horizontalConstraints)
        row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    deinit { NotificationCenter.default.removeObserver(self) }
    private var hoverButtons: [NSView & WorkspaceHoverTarget] {
        func targets(in view: NSView) -> [NSView & WorkspaceHoverTarget] {
            if let target = view as? (NSView & WorkspaceHoverTarget) { return [target] }
            return view.subviews.flatMap { targets(in: $0) }
        }
        return row.arrangedSubviews.flatMap { targets(in: $0) }
    }
    private func clearButtonHover() {
        for button in hoverButtons { button.hoverFeedback.setHovered(false, animated: false) }
    }
    private func updateHoverObservation() {
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        guard coordinatesButtonHover, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        contentView.postsBoundsChangedNotifications = true
        contentView.postsFrameChangedNotifications = true; row.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(hoverGeometryChanged), name: NSView.boundsDidChangeNotification, object: contentView)
        for view in [contentView, row] {
            center.addObserver(self, selector: #selector(hoverGeometryChanged), name: NSView.frameDidChangeNotification, object: view)
        }
    }
    @objc private func hoverGeometryChanged(_ notification: Notification) { reconcileButtonHover(); onViewportChanged?() }
    func reconcileButtonHover(animated: Bool = false) {
        guard coordinatesButtonHover, let window, !isHiddenOrHasHiddenAncestor else {
            if coordinatesButtonHover { clearButtonHover() }; return
        }
        let location = hoverLocation(window)
        var hit = workspaceHoverHit(in: window, at: location)
        var hovered: (NSView & WorkspaceHoverTarget)?
        while let current = hit {
            if let button = current as? (NSView & WorkspaceHoverTarget), button.isDescendant(of: row),
               (button as? NSControl)?.isEnabled != false, button.hoverFeedback.enabled, !button.isHiddenOrHasHiddenAncestor,
               button.visibleRect.contains(button.convert(location, from: nil)) {
                hovered = button; break
            }
            hit = current.superview
        }
        // Clear old owners immediately; fading them out leaves a trail during scrolling.
        for button in hoverButtons where button !== hovered { button.hoverFeedback.setHovered(false, animated: false) }
        hovered?.hoverFeedback.setHovered(true, animated: animated)
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if coordinatesButtonHover { clearButtonHover() }
        NotificationCenter.default.removeObserver(self)
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateHoverObservation(); reconcileButtonHover() }
    override func viewDidHide() { super.viewDidHide(); updateHoverObservation(); if coordinatesButtonHover { clearButtonHover() } }
    override func viewDidUnhide() { super.viewDidUnhide(); updateHoverObservation(); reconcileButtonHover() }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenuProvider?() ?? super.menu(for: event) }
    override func scrollWheel(with event: NSEvent) {
        defer { reconcileButtonHover() }
        if isVertical { super.scrollWheel(with: event); return }
        if let overflow = enclosingScrollView as? HorizontalOverflowView, overflow.canScroll(with: event) {
            overflow.scrollWheel(with: event); return
        }
        guard scrollsVerticallyToHorizontally, abs(event.scrollingDeltaX) < abs(event.scrollingDeltaY) else {
            super.scrollWheel(with: event); return
        }
        scrollHorizontally(by: -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 12))
    }
    func scrollHorizontally(by delta: CGFloat) {
        guard delta.isFinite else { return }
        let limit = max(0, row.bounds.width - contentView.bounds.width)
        let x = min(limit, max(0, contentView.bounds.minX + delta))
        contentView.scroll(to: NSPoint(x: x, y: 0)); reflectScrolledClipView(contentView)
        reconcileButtonHover(); onViewportChanged?()
    }
    func replace(_ views: [NSView]) {
        if coordinatesButtonHover { clearButtonHover() }
        NSLayoutConstraint.deactivate(itemWidthConstraints); itemWidthConstraints = []
        for view in row.arrangedSubviews { row.removeArrangedSubview(view); view.removeFromSuperview() }
        for view in views {
            view.setContentHuggingPriority(isVertical ? .defaultLow : .required, for: .horizontal)
            if isVertical { view.setContentHuggingPriority(.required, for: .vertical) }
            view.setContentCompressionResistancePriority(isVertical ? .defaultLow : .required, for: .horizontal)
            if isVertical {
                itemWidthConstraints.append(view.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -12))
                (view as? NSButton)?.cell?.lineBreakMode = .byTruncatingMiddle
            }
            row.addArrangedSubview(view)
        }
        NSLayoutConstraint.activate(itemWidthConstraints)
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        let dimension = isVertical ? spacer.heightAnchor : spacer.widthAnchor
        dimension.constraint(greaterThanOrEqualToConstant: 0).isActive = true
        let preferEmpty = dimension.constraint(equalToConstant: 0)
        preferEmpty.priority = NSLayoutConstraint.Priority(1)
        preferEmpty.isActive = true
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: isVertical ? .vertical : .horizontal)
        row.addArrangedSubview(spacer)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        if scrollsVerticallyToHorizontally && !isVertical { scrollHorizontally(by: 0) }
        reconcileButtonHover(); onViewportChanged?()
    }
}
@MainActor
final class FileDropView: NSView {
    var onFiles: (([URL]) -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([.fileURL]) }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func urls(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { urls(sender).isEmpty ? [] : .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let selected = urls(sender)
        RuntimeLog.shared.debug("ui", "terminal_file_drop", fields: ["file_count": String(selected.count), "has_handler": String(onFiles != nil)])
        guard !selected.isEmpty, let onFiles else { return false }
        onFiles(selected); return true
    }
}
