import AppKit

/// Each surface paints its tint once. Parent containers stay clear, so a terminal's
/// background opacity does not accumulate with the opacity of its workspace.
@MainActor
class WorkspaceBackgroundSurface: NSView {
    var backgroundOpacity: CGFloat = 1 {
        didSet { if backgroundOpacity != oldValue { needsDisplay = true } }
    }
    override var isOpaque: Bool { backgroundOpacity >= 1 }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.withAlphaComponent(backgroundOpacity).setFill()
        bounds.fill()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
final class WorkspaceBackgroundView: NSView {
    let effect = NSVisualEffectView()
    let titlebarBackground = WorkspaceBackgroundSurface()
    private let backdropBlur: WindowBackdropBlur
    private(set) var requestedBlurRadius = 0
    private(set) var usesWindowServerBlur = false

    override convenience init(frame: NSRect) {
        self.init(frame: frame, backdropBlur: WindowBackdropBlur())
    }
    init(frame: NSRect, backdropBlur: WindowBackdropBlur) {
        self.backdropBlur = backdropBlur
        super.init(frame: frame)
        // Fixed, full-strength AppKit fallback if the optional WindowServer
        // backend is unavailable. Never reduce this view's alpha to vary blur.
        effect.material = .underWindowBackground
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.isHidden = true
        // Keep controls outside the effect view: vibrancy must not recolor text.
        pin(effect, to: self)
        addSubview(titlebarBackground)
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    isolated deinit {
        NotificationCenter.default.removeObserver(self)
        backdropBlur.clear()
    }
    func apply(_ settings: WindowOpacitySettings, forceBackdropRefresh: Bool = false) {
        requestedBlurRadius = settings.blurRadius
        refreshBackdropBlur(force: forceBackdropRefresh)
        titlebarBackground.backgroundOpacity = settings.backgroundOpacity
        needsLayout = true
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { backdropBlur.clear() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                         NSWindow.didChangeBackingPropertiesNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(reapplyBackdropBlur), name: name, object: window)
            }
        }
        refreshBackdropBlur()
    }
    @objc private func reapplyBackdropBlur() { refreshBackdropBlur(force: true) }
    func stopBackdropBlur() {
        NotificationCenter.default.removeObserver(self)
        requestedBlurRadius = 0
        usesWindowServerBlur = false
        backdropBlur.clear()
        effect.isHidden = true
    }
    private func refreshBackdropBlur(force: Bool = false) {
        effect.alphaValue = 1
        guard let window else {
            usesWindowServerBlur = false
            effect.isHidden = true
            return
        }
        let applied = backdropBlur.apply(windowNumber: window.windowNumber, radius: requestedBlurRadius, force: force)
        usesWindowServerBlur = requestedBlurRadius > 0 && applied
        effect.isHidden = requestedBlurRadius == 0 || usesWindowServerBlur
    }
    override func layout() {
        super.layout()
        // A new native window number can be assigned during a window transition.
        // The backend caches unchanged requests, so ordinary layout is free.
        refreshBackdropBlur()
        let top = safeAreaRect.maxY
        titlebarBackground.frame = NSRect(x: bounds.minX, y: top, width: bounds.width,
                                         height: max(0, bounds.maxY - top))
    }
}
