import AppKit

@MainActor
protocol HoverTooltipTarget: AnyObject {
    var tooltipFeedback: HoverTooltipFeedback { get }
}

/// Keeps the existing toolTip API while leaving native tooltip rectangles unregistered.
/// This tracking area is independent of the optional button background treatment.
@MainActor
final class HoverTooltipFeedback: NSResponder {
    private weak var view: NSView?
    private var tracking: NSTrackingArea?
    var textProvider: (() -> String?)? { didSet { invalidate(); updateTracking() } }
    var anchorProvider: (() -> NSRect?)?
    var onDismiss: (() -> Void)?
    var delay = HoverTooltipController.delay
    var resolvedText: String? {
        if let textProvider { return textProvider() }
        return text
    }
    var text: String? {
        didSet {
            guard text != oldValue else { return }
            if let view { HoverTooltipController.shared.dismiss(in: view) }
            updateTracking()
        }
    }
    init(_ view: NSView) { self.view = view; super.init() }
    required init?(coder: NSCoder) { fatalError("Use init(_:)") }
    func updateTracking() {
        guard let view else { return }
        if let tracking { view.removeTrackingArea(tracking) }
        tracking = nil
        guard textProvider != nil || text?.isEmpty == false else { return }
        let area = NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        view.addTrackingArea(area); tracking = area
        var ancestor: NSView? = view
        while let current = ancestor {
            current.postsFrameChangedNotifications = true
            if current is NSClipView { current.postsBoundsChangedNotifications = true }
            ancestor = current.superview
        }
    }
    func invalidate() {
        if let view { HoverTooltipController.shared.dismiss(in: view) }
    }
    override func mouseEntered(with event: NSEvent) { HoverTooltipController.shared.updatePointer(in: view?.window) }
    override func mouseMoved(with event: NSEvent) { HoverTooltipController.shared.updatePointer(in: view?.window) }
    override func mouseExited(with event: NSEvent) { HoverTooltipController.shared.updatePointer(in: view?.window) }
}

/// Resolves the real hit view, including controls under compact overlay scrollers.
@MainActor
func workspaceHoverHit(in window: NSWindow, at location: NSPoint) -> NSView? {
    guard let root = window.contentView else { return nil }
    let rootPoint = root.superview?.convert(location, from: nil) ?? location
    let hit = root.hitTest(rootPoint)
    if let scroller = hit as? NSScroller, let scroll = scroller.superview as? NSScrollView,
       scroll.scrollerStyle == .overlay, let document = scroll.documentView {
        return document.hitTest(document.superview?.convert(location, from: nil) ?? location)
    }
    return hit
}

@MainActor
final class HoverTooltipController: NSObject {
    static let shared = HoverTooltipController()
    static let delay: TimeInterval = 0.3
    private(set) weak var owner: NSView?
    private(set) var displayedText: String?
    private(set) var presentationDelay: TimeInterval?
    private var requestedAt: TimeInterval = 0
    private var generation = 0
    private var pending: Task<Void, Never>?
    private var panel: HoverTooltipPanel?
    private var eventMonitor: Any?
    var pointerLocation: (NSWindow) -> NSPoint = { $0.mouseLocationOutsideOfEventStream }
    var canPresent: (NSWindow) -> Bool = {
        (NSApp.isActive || $0.allowsToolTipsWhenApplicationIsInactive) && $0.isVisible && !$0.isMiniaturized
    }
    var isVisible: Bool { panel?.isVisible == true }
    var tooltipWindow: NSWindow? { panel }

    init(monitorsEvents: Bool = true) {
        super.init()
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                     NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didMiniaturizeNotification] {
            center.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(applicationInactive(_:)), name: NSApplication.didResignActiveNotification, object: nil)
        for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
            center.addObserver(self, selector: #selector(geometryChanged(_:)), name: name, object: nil)
        }
        if monitorsEvents {
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown,
                .otherMouseDown, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) }
                return event
            }
        }
    }
    isolated deinit {
        pending?.cancel()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        NotificationCenter.default.removeObserver(self)
        panel?.orderOut(nil)
    }
    func handle(_ event: NSEvent) {
        if event.type == .mouseMoved { updatePointer(in: event.window) }
        else { dismiss() }
    }
    func updatePointer(in window: NSWindow?) {
        guard let window, canPresent(window), let target = target(in: window) else { dismiss(); return }
        if owner === target {
            if isVisible, let text = (target as? HoverTooltipTarget)?.tooltipFeedback.resolvedText {
                present(text, for: target, in: window)
            }
            return
        }
        dismiss(); owner = target; requestedAt = ProcessInfo.processInfo.systemUptime
        let token = generation
        pending = Task { @MainActor [weak self, weak target] in
            let delay = (target as? HoverTooltipTarget)?.tooltipFeedback.delay ?? Self.delay
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let target, self.generation == token else { return }
            self.pending = nil
            guard let window = target.window, self.canPresent(window), self.target(in: window) === target,
                  let text = (target as? HoverTooltipTarget)?.tooltipFeedback.resolvedText, !text.isEmpty else {
                self.dismiss(); return
            }
            self.present(text, for: target, in: window)
        }
    }
    private func target(in window: NSWindow) -> NSView? {
        let location = pointerLocation(window)
        var hit = workspaceHoverHit(in: window, at: location)
        while let view = hit {
            if let target = view as? HoverTooltipTarget,
               !view.isHiddenOrHasHiddenAncestor, view.visibleRect.contains(view.convert(location, from: nil)),
               target.tooltipFeedback.resolvedText?.isEmpty == false {
                return view
            }
            hit = view.superview
        }
        return nil
    }
    func dismiss(in subtree: NSView? = nil) {
        if let subtree {
            guard let owner, owner === subtree || owner.isDescendant(of: subtree) else { return }
        }
        guard owner != nil || pending != nil || displayedText != nil else { return }
        let onDismiss = (owner as? HoverTooltipTarget)?.tooltipFeedback.onDismiss
        generation += 1; pending?.cancel(); pending = nil; owner = nil
        displayedText = nil; presentationDelay = nil; panel?.orderOut(nil)
        onDismiss?()
    }
    @objc private func applicationInactive(_ note: Notification) { dismiss() }
    @objc private func windowChanged(_ note: Notification) {
        if let window = note.object as? NSWindow, window === owner?.window { dismiss() }
    }
    @objc private func geometryChanged(_ note: Notification) {
        if let view = note.object as? NSView { dismiss(in: view) }
    }
    private func present(_ text: String, for view: NSView, in window: NSWindow) {
        let localAnchor = (view as? HoverTooltipTarget)?.tooltipFeedback.anchorProvider?() ?? view.visibleRect
        let anchor = window.convertToScreen(view.convert(localAnchor, to: nil))
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) } ?? window.screen
        guard let visible = screen?.visibleFrame else { dismiss(); return }
        let panel = self.panel ?? HoverTooltipPanel()
        self.panel = panel; panel.appearance = view.effectiveAppearance
        let size = panel.setText(text, maximumSize: NSSize(width: min(376, visible.width - 8), height: visible.height - 8))
        panel.setFrame(Self.frame(for: size, anchor: anchor, visibleFrame: visible), display: true)
        displayedText = text; presentationDelay = ProcessInfo.processInfo.systemUptime - requestedAt
        panel.orderFront(nil)
    }
    static func frame(for size: NSSize, anchor: NSRect, visibleFrame: NSRect) -> NSRect {
        let available = visibleFrame.insetBy(dx: 4, dy: 4)
        var y = anchor.minY - size.height - 6
        if y < available.minY { y = anchor.maxY + 6 }
        return NSRect(x: min(max(anchor.minX, available.minX), available.maxX - size.width),
                      y: min(max(y, available.minY), available.maxY - size.height), width: size.width, height: size.height)
    }
}

@MainActor
private final class HoverTooltipPanel: NSPanel {
    private let textField = NSTextField(wrappingLabelWithString: "")
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false; isOpaque = false; backgroundColor = .clear; hasShadow = true
        hidesOnDeactivate = true; ignoresMouseEvents = true; level = .floating
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        let background = NSVisualEffectView()
        background.material = .toolTip; background.state = .active; background.blendingMode = .behindWindow
        background.wantsLayer = true; background.layer?.cornerRadius = 5; background.layer?.masksToBounds = true
        textField.font = .systemFont(ofSize: 11); textField.textColor = .labelColor
        textField.isSelectable = false; background.addSubview(textField); contentView = background
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    func setText(_ text: String, maximumSize: NSSize) -> NSSize {
        let cell = textField.cell!
        textField.stringValue = text
        var textBounds = NSRect(x: 0, y: 0, width: max(1, maximumSize.width - 16), height: CGFloat.greatestFiniteMagnitude)
        let width = min(maximumSize.width, ceil(cell.cellSize(forBounds: textBounds).width) + 16)
        // Measure the actual cell again at its final width so its padding and wrapping fit vertically.
        textBounds.size.width = max(1, width - 16)
        if cell.cellSize(forBounds: textBounds).height + 10 > maximumSize.height {
            // Bound long commands by the actual available screen space, with an explicit ellipsis.
            let characters = Array(text)
            var lower = 0, upper = characters.count
            while lower < upper {
                let middle = (lower + upper + 1) / 2
                textField.stringValue = String(characters.prefix(middle)) + "…"
                if cell.cellSize(forBounds: textBounds).height + 10 <= maximumSize.height { lower = middle }
                else { upper = middle - 1 }
            }
            textField.stringValue = String(characters.prefix(lower)) + "…"
        }
        let height = min(maximumSize.height, ceil(cell.cellSize(forBounds: textBounds).height) + 10)
        let size = NSSize(width: width, height: height)
        textField.frame = NSRect(x: 8, y: 5, width: size.width - 16, height: size.height - 10)
        contentView?.setFrameSize(size)
        return size
    }
}
