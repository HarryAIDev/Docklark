import AppKit
import SessionCore

@MainActor
final class AIProviderBrandView: NSImageView {
    var brandID = "custom" { didSet { updateImage() } }
    init(_ brand: String, size: CGFloat = 36) {
        super.init(frame: .zero); brandID = brand; imageScaling = .scaleProportionallyUpOrDown
        contentTintColor = .labelColor
        widthAnchor.constraint(equalToConstant: size).isActive = true; heightAnchor.constraint(equalToConstant: size).isActive = true; updateImage()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateImage() }
    private func updateImage() { image = Self.icon(brandID) }
    static func icon(_ brand: String, size: CGFloat = 18) -> NSImage? {
        // Every bundled brand asset is monochrome. Keep one alpha mask so a
        // retained menu image follows its host control's current appearance,
        // including window overrides and disabled/selected menu items.
        let image = AIProviderPreset.iconData(brand, dark: false).flatMap(NSImage.init(data:)) ?? NSImage(systemSymbolName: "network", accessibilityDescription: "自定义服务")
        let copy = image?.copy() as? NSImage; copy?.size = NSSize(width: size, height: size)
        copy?.isTemplate = true
        return copy
    }
}

@MainActor
func aiSettingsCard(_ title: String, views: [NSView]) -> NSBox {
    let heading = NSTextField(labelWithString: title); heading.font = .systemFont(ofSize: 13, weight: .semibold)
    let stack = NSStackView(views: [heading] + views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 9
    for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    let box = NSBox(); box.boxType = .custom; box.titlePosition = .noTitle; box.cornerRadius = 12
    box.fillColor = .controlBackgroundColor; box.borderColor = .separatorColor; box.borderWidth = 1; box.contentViewMargins = .zero
    pin(stack, to: box.contentView!, inset: 14); return box
}

@MainActor
func aiSettingsDivider() -> NSBox { let view = NSBox(); view.boxType = .separator; view.widthAnchor.constraint(equalToConstant: 1).isActive = true; return view }
