import AppKit
import SessionCore

@MainActor
final class OnboardingSurface: NSView {
    var onAppearanceChange: (() -> Void)?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) { NSColor.windowBackgroundColor.setFill(); bounds.fill() }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); needsDisplay = true; onAppearanceChange?()
    }
}

@MainActor
final class OnboardingCard: NSButton {
    override var isFlipped: Bool { false }
    var detail = ""
    var thumbnail: NSImage? { didSet { needsDisplay = true } }
    var chosen = false { didSet { setAccessibilityValue(chosen ? 1 : 0); needsDisplay = true } }
    var onChoose: (() -> Void)?
    var onArrow: ((Int) -> Void)?
    static func accent(dark: Bool) -> NSColor { SearchColorSettings.color(dark ? 0xD4EF87 : 0x334C24) }

    init(title: String, detail: String, frame: NSRect) {
        super.init(frame: frame)
        self.title = title; self.detail = detail; isBordered = false
        target = self; action = #selector(choose); setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title); setAccessibilityHelp(detail)
    }
    required init?(coder: NSCoder) { fatalError("Use init(title:detail:frame:)") }
    override var acceptsFirstResponder: Bool { true }
    @objc private func choose() { onChoose?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 123 || event.keyCode == 124 { onArrow?(event.keyCode == 123 ? -1 : 1) }
        else { super.keyDown(with: event) }
    }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let accent = Self.accent(dark: dark), box = bounds.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12)
        (chosen ? accent.withAlphaComponent(dark ? 0.10 : 0.06) : NSColor.controlBackgroundColor).setFill(); path.fill()
        (chosen ? accent : NSColor.separatorColor).setStroke(); path.lineWidth = chosen ? 2 : 1; path.stroke()
        if let thumbnail {
            let width = bounds.width - 26, height = width * thumbnail.size.height / thumbnail.size.width
            thumbnail.draw(in: NSRect(x: 13, y: 78 + (bounds.height - 94 - height) / 2, width: width, height: height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: [.interpolation: NSImageInterpolation.high])
        }
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center
        let titleY: CGFloat = thumbnail == nil ? bounds.midY + 2 : 45
        (title as NSString).draw(in: NSRect(x: 10, y: titleY, width: bounds.width - 20, height: 25),
            withAttributes: [.font: NSFont.systemFont(ofSize: thumbnail == nil ? 21 : 16, weight: .semibold), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        (detail as NSString).draw(in: NSRect(x: 10, y: titleY - 26, width: bounds.width - 20, height: 22),
            withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph])
        if chosen {
            let rect = NSRect(x: bounds.width - 32, y: bounds.height - 32, width: 20, height: 20)
            accent.setFill(); NSBezierPath(ovalIn: rect).fill()
            let mark = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [dark ? .black : .white]))
            mark?.draw(in: rect.insetBy(dx: 4, dy: 4))
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// App-owned popover avoids an English-only system color panel during live setup localization.
@MainActor
final class OnboardingColorEditor: NSView, NSTextFieldDelegate, NSPopoverDelegate {
    let hex = NSTextField()
    let swatch = NSButton()
    private let localizer: Localizer
    private let role: String
    private var popover: NSPopover?
    private var channels: [NSTextField] = []
    private var popoverError: NSTextField?
    private(set) var value: UInt32
    private var invalidRGB = false
    var onChange: ((UInt32?, Bool) -> Void)?
    var isValid: Bool { RGBColor.parse(hex.stringValue) != nil && !invalidRGB }

    init(value: UInt32, role: String, localizer: Localizer) {
        self.value = value; self.role = role; self.localizer = localizer
        super.init(frame: NSRect(x: 0, y: 0, width: 142, height: 24))
        swatch.frame = NSRect(x: 0, y: 0, width: 32, height: 24); swatch.isBordered = false
        swatch.target = self; swatch.action = #selector(openRGB); swatch.setAccessibilityLabel(role + " RGB")
        hex.frame = NSRect(x: 39, y: 0, width: 103, height: 24)
        hex.font = .monospacedSystemFont(ofSize: 11, weight: .regular); hex.delegate = self
        hex.setAccessibilityLabel(role + " HEX"); hex.toolTip = localizer.text("onboarding.invalid_color")
        addSubview(swatch); addSubview(hex); display(value)
    }
    required init?(coder: NSCoder) { fatalError("Use init(value:role:localizer:)") }
    private func display(_ rgb: UInt32) {
        value = rgb; hex.stringValue = RGBColor.hex(rgb); hex.textColor = .labelColor
        let image = NSImage(size: NSSize(width: 28, height: 20), flipped: false) { rect in
            SearchColorSettings.color(rgb).setFill()
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
            path.fill(); NSColor.separatorColor.setStroke(); path.stroke(); return true
        }
        swatch.image = image
    }
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === hex {
            invalidRGB = false
            if let rgb = RGBColor.parse(hex.stringValue) {
                let input = hex.stringValue; display(rgb); hex.stringValue = input; onChange?(rgb, true)
            } else { hex.textColor = .systemRed; onChange?(nil, false) }
            return
        }
        let values = channels.map { Int($0.stringValue) }
        invalidRGB = values.contains { $0 == nil || !(0...255).contains($0!) }
        for field in channels { field.textColor = Int(field.stringValue).map { (0...255).contains($0) } == true ? .labelColor : .systemRed }
        popoverError?.isHidden = !invalidRGB
        if !invalidRGB {
            let rgb = UInt32(values[0]!) << 16 | UInt32(values[1]!) << 8 | UInt32(values[2]!)
            display(rgb); onChange?(rgb, true)
        } else { onChange?(nil, false) }
    }
    @objc private func openRGB() {
        if popover != nil { return }
        let controller = NSViewController(); controller.view = OnboardingSurface(frame: NSRect(x: 0, y: 0, width: 240, height: 156))
        let heading = label(role); heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.frame = NSRect(x: 14, y: 12, width: 212, height: 22); controller.view.addSubview(heading)
        channels = []
        for (index, name) in ["red", "green", "blue"].enumerated() {
            let title = label(localizer.text("onboarding." + name), small: true)
            title.frame = NSRect(x: 14 + index * 73, y: 42, width: 66, height: 18); controller.view.addSubview(title)
            let field = NSTextField(frame: NSRect(x: 14 + index * 73, y: 64, width: 66, height: 24))
            field.stringValue = String((value >> (16 - index * 8)) & 255); field.delegate = self
            field.setAccessibilityLabel(title.stringValue); controller.view.addSubview(field); channels.append(field)
        }
        let error = NSTextField(wrappingLabelWithString: localizer.text("onboarding.invalid_color"))
        error.font = .systemFont(ofSize: 11); error.textColor = .systemRed
        error.frame = NSRect(x: 14, y: 98, width: 212, height: 44); error.isHidden = true
        controller.view.addSubview(error); popoverError = error
        let popover = NSPopover(); popover.contentViewController = controller; popover.behavior = .transient; popover.delegate = self
        self.popover = popover; popover.show(relativeTo: swatch.bounds, of: swatch, preferredEdge: .maxY)
        controller.view.window?.makeFirstResponder(channels.first)
    }
    func popoverDidClose(_ notification: Notification) {
        popover = nil; channels = []; popoverError = nil
        // An unfinished RGB edit reverts to the last valid value when dismissed.
        invalidRGB = false; onChange?(RGBColor.parse(hex.stringValue), isValid)
    }
}
