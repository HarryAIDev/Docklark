import AppKit
import SessionCore

@MainActor
enum FolderColorStyle {
    static func image(_ rgb: UInt32?) -> NSImage? {
        let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: toolText("目录颜色", "Folder color"))?
            .withSymbolConfiguration(.init(paletteColors: [rgb.map(SearchColorSettings.color) ?? .secondaryLabelColor]))
        image?.isTemplate = false
        return image
    }
    static func label(_ title: String, color: UInt32?) -> NSView {
        let field = NSTextField(labelWithString: title)
        field.font = .systemFont(ofSize: 11); field.lineBreakMode = .byTruncatingMiddle
        let dot = NSImageView(image: image(color) ?? NSImage())
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 9).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 9).isActive = true
        let row = NSStackView(views: [dot, field]); row.spacing = 5; row.alignment = .centerY
        row.toolTip = title; row.setAccessibilityLabel(title)
        return row
    }
    static func menu(value: UInt32?, inherited: UInt32?, select: @escaping (UInt32?) -> Void) -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        let inherit = ActionMenuItem(toolText("继承父目录颜色", "Inherit parent folder color")) { select(nil) }
        inherit.state = value == nil ? .on : .off; inherit.image = image(inherited); menu.addItem(inherit)
        menu.addItem(.separator())
        for (key, rgb) in [("common.red", UInt32(0xE57373)), ("session_tab_button.orange", 0xFFB74D),
                           ("common.yellow", 0xFFF176), ("common.green", 0x81C784), ("common.cyan", 0x4DD0E1),
                           ("common.blue", 0x64B5F6), ("session_tab_button.purple", 0xBA68C8), ("session_tab_button.light_gray", 0xD9D9D9)] {
            let item = ActionMenuItem(L10n.text(key)) { select(rgb) }
            item.state = value == rgb ? .on : .off; item.image = image(rgb); menu.addItem(item)
        }
        menu.addItem(ActionMenuItem(L10n.text("common.custom_color")) {
            let editor = ColorValueEditor(value ?? inherited ?? WorkspaceTabAppearance.defaultRGB)
            let alert = NSAlert(); alert.messageText = toolText("目录颜色", "Folder color")
            alert.informativeText = toolText("子目录和未单独设色的连接将继承此颜色。", "Subfolders and connections without their own color inherit this color.")
            editor.frame = NSRect(x: 0, y: 0, width: 180, height: 30); alert.accessoryView = editor
            alert.addButton(withTitle: L10n.text("common.ok")); alert.addButton(withTitle: L10n.text("common.cancel"))
            while alert.runModal() == .alertFirstButtonReturn {
                if let rgb = editor.rgb { select(rgb); return }
                message(L10n.text("common.invalid_color_format"))
            }
        })
        return menu
    }
}
