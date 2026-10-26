import AppKit
import SessionCore

extension NSColor {
    var rgbValue: UInt32? {
        guard let rgb = usingColorSpace(.sRGB) else { return nil }
        func byte(_ component: CGFloat) -> UInt32 {
            component.isFinite ? UInt32((min(1, max(0, component)) * 255).rounded()) : 0
        }
        return byte(rgb.redComponent) << 16 | byte(rgb.greenComponent) << 8 | byte(rgb.blueComponent)
    }
}

/// Shared by the palette editor and connection/tab color controls.
@MainActor
final class ColorValueEditor: NSStackView, NSTextFieldDelegate {
    let well = NSColorWell()
    let hex = NSTextField()
    var onChange: ((UInt32) -> Void)?
    var isValid: Bool { RGBColor.parse(hex.stringValue) != nil }
    var rgb: UInt32? { RGBColor.parse(hex.stringValue) }
    var isEnabled = true { didSet { well.isEnabled = isEnabled; hex.isEnabled = isEnabled } }
    init(_ rgb: UInt32) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        orientation = .horizontal; spacing = 6; alignment = .centerY; distribution = .fill
        well.colorWellStyle = .minimal; well.target = self; well.action = #selector(colorChanged)
        well.supportsAlpha = false
        hex.font = .monospacedSystemFont(ofSize: 12, weight: .regular); hex.delegate = self
        hex.placeholderString = "#RRGGBB"; hex.toolTip = L10n.text("color_value_editor.six_digit_hexadecimal_rgb_color_such_as_d9d9d9")
        addArrangedSubview(well); addArrangedSubview(hex)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 124), heightAnchor.constraint(equalToConstant: 24),
            well.widthAnchor.constraint(equalToConstant: 30), well.heightAnchor.constraint(equalToConstant: 24),
            hex.widthAnchor.constraint(equalToConstant: 88), hex.heightAnchor.constraint(equalToConstant: 24)
        ])
        display(rgb)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func display(_ rgb: UInt32) {
        well.color = SearchColorSettings.color(rgb); hex.stringValue = RGBColor.hex(rgb); hex.textColor = .labelColor
    }
    @objc private func colorChanged() {
        guard let value = well.color.rgbValue else { return }
        display(value); onChange?(value)
    }
    func controlTextDidChange(_ notification: Notification) {
        guard let value = rgb else { hex.textColor = .systemRed; return }
        hex.textColor = .labelColor; well.color = SearchColorSettings.color(value); onChange?(value)
    }
}

@MainActor
final class TabColorPicker: NSStackView {
    let useDefault = NSButton(checkboxWithTitle: L10n.text("color_value_editor.default_light_gray"), target: nil, action: nil)
    let color = ColorValueEditor(0xD9D9D9)
    var value: UInt32? { useDefault.state == .on ? nil : color.rgb }
    var isValid: Bool { useDefault.state == .on || color.isValid }
    init(value: UInt32?) {
        super.init(frame: .zero)
        useDefault.title = toolText("继承目录颜色", "Inherit folder color")
        useDefault.toolTip = toolText("目录未设置颜色时使用默认浅灰色。", "Use light gray when the folder has no color.")
        orientation = .horizontal; spacing = 12
        addArrangedSubview(useDefault); addArrangedSubview(color)
        useDefault.target = self; useDefault.action = #selector(toggleDefault)
        set(value)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func set(_ value: UInt32?) {
        useDefault.state = value == nil ? .on : .off; color.display(value ?? 0xD9D9D9); toggleDefault()
    }
    @objc private func toggleDefault() { color.isEnabled = useDefault.state != .on }
}
