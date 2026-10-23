import Foundation

/// Portable RGB values. Alpha belongs to the workspace window, not a color scheme.
public enum RGBColor {
    public static func parse(_ text: String) -> UInt32? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard digits.utf8.count == 6, digits.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return UInt32(digits, radix: 16)
    }
    public static func hex(_ rgb: UInt32) -> String { String(format: "#%06X", rgb) }
    public static func luminance(_ rgb: UInt32) -> Double {
        func linear(_ byte: UInt32) -> Double {
            let c = Double(byte) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear((rgb >> 16) & 255) + 0.7152 * linear((rgb >> 8) & 255) + 0.0722 * linear(rgb & 255)
    }
    public static func contrastingForeground(_ rgb: UInt32) -> UInt32 { luminance(rgb) > 0.179 ? 0 : 0xFFFFFF }
}

public struct TerminalPalette: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var foreground: UInt32
    public var background: UInt32
    public var ansi: [UInt32]
    public var cursor: UInt32
    public var cursorText: UInt32
    public var selectionForeground: UInt32
    public var selectionBackground: UInt32
    public var standard256Colors: Bool

    public init(id: String, name: String, foreground: UInt32, background: UInt32, ansi: [UInt32],
                cursor: UInt32? = nil, cursorText: UInt32? = nil,
                selectionForeground: UInt32 = 0, selectionBackground: UInt32 = 0x00A6B2,
                standard256Colors: Bool = false) {
        self.id = id; self.name = name; self.foreground = foreground; self.background = background; self.ansi = ansi
        self.cursor = cursor ?? foreground; self.cursorText = cursorText ?? background
        self.selectionForeground = selectionForeground; self.selectionBackground = selectionBackground
        self.standard256Colors = standard256Colors
    }
    public var isDark: Bool { RGBColor.luminance(background) < RGBColor.luminance(foreground) }
    public var isBuiltIn: Bool { Self.builtIns.contains { $0.id == id } }
    /// Preserve serialized names while localizing built-in display names.
    public var displayName: String {
        displayName(using: L10n.current)
    }
    public func displayName(using localizer: Localizer) -> String {
        let key: String? = switch id {
        case Self.darkID: "palette.classic_dark"
        case Self.lightID: "palette.classic_light"
        case "builtin.ansi-dark": "palette.ansi_dark"
        case "builtin.ansi-light": "palette.ansi_light"
        case "builtin.soft-dark": "palette.soft_dark"
        case "builtin.soft-light": "palette.soft_light"
        default: nil
        }
        return key.map { localizer.text($0) } ?? name
    }
    public func validate(using localizer: Localizer = L10n.current) throws {
        guard !id.isEmpty, id.utf8.count <= 128,
              !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 256,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationError(localizer.text("terminal_palette.invalid_color_scheme_name_or_id"))
        }
        guard ansi.count == 16,
              (ansi + [foreground, background, cursor, cursorText, selectionForeground, selectionBackground]).allSatisfy({ $0 <= 0xFFFFFF }) else {
            throw ConfigurationError(localizer.text("terminal_palette.color_schemes_must_contain_16_ansi_colors_with_values"))
        }
    }
    public func copied(name: String) -> Self {
        var result = self; result.id = "custom.\(UUID().uuidString.lowercased())"; result.name = name; return result
    }

    public static let darkID = "builtin.dark"
    public static let lightID = "builtin.light"
    public static let systemID = "builtin.system"
    public static func legacyID(_ scheme: TerminalColorScheme) -> String {
        switch scheme { case .dark: darkID; case .light: lightID; case .system: systemID }
    }

    // The classic / ANSI / soft / XTerm tables match the corresponding tables in
    // the bundled SwiftTerm Colors.swift (Terminal.app, VGA, Tango and xterm).
    private static let classic: [UInt32] = [
        0x000000, 0xC23621, 0x25BC24, 0xADAD27, 0x492EE1, 0xD338D3, 0x33BBC8, 0xCBCCCD,
        0x818383, 0xFC391F, 0x31E722, 0xEAEC23, 0x5833FF, 0xF935F8, 0x14F0F0, 0xE9EBEB
    ]
    private static let vga: [UInt32] = [
        0x000000, 0xAA0000, 0x00AA00, 0xAA5500, 0x0000AA, 0xAA00AA, 0x00AAAA, 0xAAAAAA,
        0x555555, 0xFF5555, 0x55FF55, 0xFFFF55, 0x5555FF, 0xFF55FF, 0x55FFFF, 0xFFFFFF
    ]
    private static let soft: [UInt32] = [
        0x2E3436, 0xCC0000, 0x4E9A06, 0xC4A000, 0x3465A4, 0x75507B, 0x06989A, 0xD3D7CF,
        0x555753, 0xEF2929, 0x8AE234, 0xFCE94F, 0x729FCF, 0xAD7FA8, 0x34E2E2, 0xEEEEEC
    ]
    private static let xterm: [UInt32] = [
        0x000000, 0xCD0000, 0x00CD00, 0xCDCD00, 0x0000EE, 0xCD00CD, 0x00CDCD, 0xE5E5E5,
        0x7F7F7F, 0xFF0000, 0x00FF00, 0xFFFF00, 0x5C5CFF, 0xFF00FF, 0x00FFFF, 0xFFFFFF
    ]
    public static let builtIns: [Self] = [
        Self(id: darkID, name: "经典黑底", foreground: 0xEBEBEB, background: 0, ansi: classic),
        Self(id: lightID, name: "经典浅色", foreground: 0x1A1A1A, background: 0xFFFFFF, ansi: classic),
        Self(id: "builtin.ansi-dark", name: "ANSI 黑底", foreground: 0xAAAAAA, background: 0, ansi: vga),
        Self(id: "builtin.ansi-light", name: "ANSI 白底", foreground: 0, background: 0xFFFFFF, ansi: vga),
        Self(id: "builtin.soft-dark", name: "柔和黑底", foreground: 0xD3D7CF, background: 0x202426, ansi: soft),
        Self(id: "builtin.soft-light", name: "柔和白底", foreground: 0x2E3436, background: 0xF5F5F0, ansi: soft),
        Self(id: "builtin.xterm", name: "XTerm", foreground: 0xE5E5E5, background: 0, ansi: xterm, standard256Colors: true)
    ] + popular

    public static func resolve(id: String?, legacy: TerminalColorScheme? = nil, globalID: String = darkID,
                               custom: [Self] = [], darkInterface: Bool = true) -> Self {
        let palettes = builtIns + custom
        func find(_ id: String) -> Self? {
            let resolved = id == systemID ? (darkInterface ? darkID : lightID) : id
            return palettes.first { $0.id == resolved }
        }
        if let id, let result = find(id) { return result }
        if let legacy, let result = find(legacyID(legacy)) { return result }
        return find(globalID) ?? builtIns[0]
    }
}
