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

    override init(frame: NSRect) {
        super.init(frame: frame)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.isHidden = true
        // Keep controls outside the effect view: vibrancy must not recolor text.
        pin(effect, to: self)
        addSubview(titlebarBackground)
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    func apply(_ settings: WindowOpacitySettings) {
        // Blend native frosted glass with the unblurred backdrop. This is effect
        // strength, not a private blur-radius override or opacity on the content.
        effect.alphaValue = settings.blurAlpha
        effect.isHidden = !settings.effectiveBlur
        titlebarBackground.backgroundOpacity = settings.backgroundOpacity
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let top = safeAreaRect.maxY
        titlebarBackground.frame = NSRect(x: bounds.minX, y: top, width: bounds.width,
                                         height: max(0, bounds.maxY - top))
    }
}
