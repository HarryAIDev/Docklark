import AppKit

@MainActor
final class SFTPQueueTextCell: NSTableCellView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 11); field.lineBreakMode = .byTruncatingMiddle
        textField = field; autoresizesSubviews = false; addSubview(field)
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsLayout = true }
    override func layout() {
        super.layout()
        guard let textField else { return }
        let height = min(bounds.height, textField.intrinsicContentSize.height), inset = min(4, bounds.width / 2)
        textField.frame = NSRect(x: inset, y: (bounds.height - height) / 2,
                                width: max(0, bounds.width - inset * 2), height: height)
    }
    func configure(text: String, tooltip: String) {
        textField?.stringValue = text; textField?.toolTip = tooltip; toolTip = tooltip; needsLayout = true
    }
}

@MainActor
final class SFTPAddressBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.controlBackgroundColor.setFill(); outline.fill()
        NSColor.separatorColor.setStroke(); outline.lineWidth = 1; outline.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

@MainActor
final class SFTPStatusCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("SFTP.Queue.Status")
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame); identifier = Self.reuseIdentifier
        title.font = .systemFont(ofSize: 11); title.lineBreakMode = .byTruncatingTail
        textField = title; imageView = icon
        autoresizesSubviews = false; addSubview(icon); addSubview(title)
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsLayout = true }
    override func layout() {
        super.layout()
        let size = min(14, bounds.height, max(0, bounds.width - 6))
        icon.frame = NSRect(x: min(3, bounds.width / 2), y: (bounds.height - size) / 2, width: size, height: size)
        let x = min(bounds.width, icon.frame.maxX + 5), height = min(bounds.height, title.intrinsicContentSize.height)
        title.frame = NSRect(x: x, y: (bounds.height - height) / 2, width: max(0, bounds.width - x - 3), height: height)
    }
    func configure(title: String, symbol: String, color: NSColor) {
        self.title.stringValue = title; toolTip = title
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        icon.contentTintColor = color; needsLayout = true
    }
}

@MainActor
final class SFTPProgressCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("SFTP.Queue.Progress")
    private let title = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    override init(frame: NSRect) {
        super.init(frame: frame); identifier = Self.reuseIdentifier; textField = title
        title.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        title.lineBreakMode = .byTruncatingMiddle
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.style = .bar; bar.controlSize = .small
        autoresizesSubviews = false; addSubview(title); addSubview(bar)
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsLayout = true }
    override func layout() {
        super.layout()
        let x = min(4, bounds.width / 2), width = max(0, bounds.width - x - 8)
        let height = min(bounds.height, title.intrinsicContentSize.height)
        let y = min(max(0, bounds.height - height), bounds.height / 2 + (bar.isHidden ? -height / 2 : 0))
        title.frame = NSRect(x: x, y: y, width: width, height: height)
        bar.frame = NSRect(x: x, y: max(0, y - 8), width: width, height: min(4, bounds.height))
    }
    func configure(title: String, fraction: Double?) {
        self.title.stringValue = title; toolTip = title
        bar.isHidden = fraction == nil; bar.doubleValue = fraction ?? 0
        bar.setAccessibilityLabel(title); needsLayout = true
    }
}
