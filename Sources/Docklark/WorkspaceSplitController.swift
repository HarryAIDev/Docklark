import AppKit
import SessionCore

@MainActor
final class WorkspaceSplitController: NSSplitViewController {
    private var preferredRatio: Double
    private var initializingPosition = true
    private var positioning = false
    private var lastAvailable: CGFloat = 0
    private var dividerHandle: SplitDividerHandle?
    private var firstMinimum: CGFloat
    private var secondMinimum: CGFloat
    var onRatioChanged: ((Double) -> Void)?

    init(horizontal: Bool, ratio: Double, first: NSViewController, second: NSViewController,
         firstMinimum: (width: Double, height: Double), secondMinimum: (width: Double, height: Double)) {
        preferredRatio = ratio.isFinite ? min(0.99, max(0.01, ratio)) : 0.5
        self.firstMinimum = CGFloat(horizontal ? firstMinimum.width : firstMinimum.height)
        self.secondMinimum = CGFloat(horizontal ? secondMinimum.width : secondMinimum.height)
        super.init(nibName: nil, bundle: nil)
        splitView = WorkspaceSplitSurface(); splitView.isVertical = horizontal; splitView.dividerStyle = .thin
        for (controller, minimum) in [(first, self.firstMinimum), (second, self.secondMinimum)] {
            let item = NSSplitViewItem(viewController: controller)
            item.minimumThickness = minimum; item.canCollapse = false; addSplitViewItem(item)
        }
        // Pin the custom surface to AppKit's controller wrapper. Autoresizing masks
        // can retain a stale trailing margin after compact chrome changes its size.
        if splitView !== view { pin(splitView, to: view) }
        NotificationCenter.default.addObserver(self, selector: #selector(dividerChanged),
                                               name: NSSplitView.didResizeSubviewsNotification, object: splitView)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func updateMinimums(first: (width: Double, height: Double), second: (width: Double, height: Double)) {
        let a = CGFloat(splitView.isVertical ? first.width : first.height), b = CGFloat(splitView.isVertical ? second.width : second.height)
        guard a != firstMinimum || b != secondMinimum else { return }
        positioning = true
        firstMinimum = a; secondMinimum = b
        splitViewItems[0].minimumThickness = a; splitViewItems[1].minimumThickness = b
        dividerHandle?.updateMinimums(first: a, second: b)
        positioning = false; restoreRatioForSize()
    }
    private var available: CGFloat { (splitView.isVertical ? splitView.bounds.width : splitView.bounds.height) - splitView.dividerThickness }
    private func installDividerHandle() {
        splitView.arrangesAllSubviews = false
        let handle = SplitDividerHandle(split: splitView, firstMinimum: firstMinimum, secondMinimum: secondMinimum)
        splitView.addSubview(handle); dividerHandle = handle
    }
    private func layoutHandle() {
        guard let handle = dividerHandle, splitView.arrangedSubviews.count == 2 else { return }
        let first = splitView.arrangedSubviews[0].frame, second = splitView.arrangedSubviews[1].frame
        if splitView.isVertical {
            let center = (first.maxX + second.minX) / 2
            handle.frame = NSRect(x: center - 6, y: splitView.bounds.minY, width: 12, height: splitView.bounds.height)
        } else {
            let center = splitView.isFlipped ? (first.maxY + second.minY) / 2 : (first.minY + second.maxY) / 2
            handle.frame = NSRect(x: splitView.bounds.minX, y: center - 6, width: splitView.bounds.width, height: 12)
        }
        splitView.window?.invalidateCursorRects(for: handle)
    }
    private func restoreRatioForSize() {
        guard !positioning, view.window != nil, available >= firstMinimum + secondMinimum else { layoutHandle(); return }
        positioning = true
        let space = available
        let value = WorkspaceSplitSizing.position(proposed: Double(space) * preferredRatio, available: Double(space),
                                                 firstMinimum: Double(firstMinimum), secondMinimum: Double(secondMinimum))
        splitView.setPosition(CGFloat(value), ofDividerAt: 0)
        lastAvailable = space; initializingPosition = false; positioning = false
        layoutHandle()
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        guard splitView.arrangedSubviews.count == 2 else { return }
        if dividerHandle == nil { installDividerHandle() }
        if initializingPosition || abs(available - lastAvailable) > 0.5 { restoreRatioForSize() }
        else { layoutHandle() }
    }
    @objc private func dividerChanged() {
        guard !positioning, splitView.arrangedSubviews.count == 2, available > 0 else { return }
        if initializingPosition || abs(available - lastAvailable) > 0.5 { restoreRatioForSize(); return }
        layoutHandle()
        let first = splitView.arrangedSubviews[0].frame
        preferredRatio = Double((splitView.isVertical ? first.width : first.height) / available)
        onRatioChanged?(preferredRatio)
    }
}

@MainActor
final class WorkspaceSplitSurface: NSSplitView {
    private var handle: SplitDividerHandle? { subviews.compactMap { $0 as? SplitDividerHandle }.first }
    override var dividerColor: NSColor { NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1) }
    override func drawDivider(in rect: NSRect) {
        // System separators are translucent; panel boundaries must cover the glass backdrop.
        dividerColor.setFill()
        rect.fill()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let handle, handle.frame.contains(convert(point, from: superview)) { return handle }
        return super.hitTest(point)
    }
    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren() ?? []
        return handle.map { children + [$0] } ?? children
    }
    nonisolated override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard Thread.isMainThread else { return super.accessibilityHitTest(point) }
        let match: SplitDividerHandle? = MainActor.assumeIsolated {
            guard let handle, handle.accessibilityFrame().contains(point) else { return nil }
            return handle
        }
        return match ?? super.accessibilityHitTest(point)
    }
}

@MainActor
final class SplitDividerHandle: NSView {
    var onMove: ((CGFloat) -> Void)?
    private weak var split: NSSplitView?
    private var firstMinimum: CGFloat
    private var secondMinimum: CGFloat
    private struct Drag {
        let original: CGFloat
        let start: NSPoint
        let terminals: [DocklarkTerminalView]
    }
    private var drag: Drag?
    init(split: NSSplitView, firstMinimum: CGFloat = 0, secondMinimum: CGFloat = 0) {
        self.split = split; self.firstMinimum = firstMinimum; self.secondMinimum = secondMinimum
        super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.splitter)
        setAccessibilityLabel(L10n.text("workspace_split_controller.adjust_split_ratio_double_click_to_balance_use_arrow")); setAccessibilityEnabled(true)
    }
    required init?(coder: NSCoder) { fatalError("Use init(split:)") }
    func updateMinimums(first: CGFloat, second: CGFloat) { firstMinimum = first; secondMinimum = second }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: split?.isVertical == true ? .resizeLeftRight : .resizeUpDown) }
    private func move(to proposed: CGFloat) {
        guard let split else { return }
        let available = (split.isVertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
        let position = WorkspaceSplitSizing.position(proposed: Double(proposed), available: Double(available),
                                                    firstMinimum: Double(firstMinimum), secondMinimum: Double(secondMinimum))
        if let onMove { onMove(CGFloat(position)) }
        else { split.setPosition(CGFloat(position), ofDividerAt: 0) }
    }
    override func mouseDown(with event: NSEvent) {
        guard let split, let window, let first = split.arrangedSubviews.first else { return }
        window.makeFirstResponder(self)
        if event.clickCount == 2 {
            move(to: ((split.isVertical ? split.bounds.width : split.bounds.height) - split.dividerThickness) / 2); return
        }
        finishDrag(cancelled: false)
        func terminals(in view: NSView) -> [DocklarkTerminalView] {
            if let terminal = view as? DocklarkTerminalView { return [terminal] }
            return view.subviews.flatMap { terminals(in: $0) }
        }
        let views = split.arrangedSubviews.flatMap { terminals(in: $0) }
        views.forEach { $0.beginInteractiveResize() }
        drag = Drag(original: split.isVertical ? first.frame.width : first.frame.height,
                    start: split.convert(event.locationInWindow, from: nil), terminals: views)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let split, let drag else { return }
        let point = split.convert(event.locationInWindow, from: nil)
        let delta = split.isVertical ? point.x - drag.start.x : (split.isFlipped ? point.y - drag.start.y : drag.start.y - point.y)
        move(to: drag.original + delta)
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event); finishDrag(cancelled: false)
    }
    private func finishDrag(cancelled: Bool) {
        guard let drag else { return }; self.drag = nil
        if cancelled { move(to: drag.original) }
        split?.layoutSubtreeIfNeeded()
        drag.terminals.forEach { $0.endInteractiveResize() }
    }
    override func cancelOperation(_ sender: Any?) { finishDrag(cancelled: true) }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { finishDrag(cancelled: true) }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus),
                name: NSWindow.didResignKeyNotification, object: window)
        }
    }
    @objc private func windowLostFocus(_ notification: Notification) { finishDrag(cancelled: true) }
    override func keyDown(with event: NSEvent) {
        if drag != nil {
            if event.keyCode == 53 { finishDrag(cancelled: true) }
            return
        }
        guard let split, let first = split.arrangedSubviews.first else { return }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 40 : 10
        let delta: CGFloat
        switch event.keyCode {
        case 123: delta = split.isVertical ? -step : 0
        case 124: delta = split.isVertical ? step : 0
        case 125: delta = split.isVertical ? 0 : step
        case 126: delta = split.isVertical ? 0 : -step
        default: super.keyDown(with: event); return
        }
        move(to: (split.isVertical ? first.frame.width : first.frame.height) + delta)
    }
}
