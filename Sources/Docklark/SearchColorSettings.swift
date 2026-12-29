import AppKit
import SwiftTerm

@MainActor
final class SearchColorSettings: NSObject {
    static let shared = SearchColorSettings()
    static let changed = Notification.Name("Docklark.SearchColorsChanged")
    static let defaultMatch: UInt32 = 0xFFD54F
    static let defaultCurrent: UInt32 = 0x00A6B2
    private static let presets: [(match: UInt32, current: UInt32)] = [
        (defaultMatch, defaultCurrent), (0x84C5FF, 0x2563EB), (0xFF9FAE, 0xD81B60), (0x92E4A9, 0x008557),
        (0xC9A6FF, 0x7C3AED), (0xFFB476, 0xC2410C), (0x7FE4E0, 0x047481), (0xD7E77B, 0x5D7907)
    ]
    static var slotCount: Int { presets.count }
    private let defaults: UserDefaults
    private var values = presets
    var matchRGB: UInt32 { values[0].match }
    var currentRGB: UInt32 { values[0].current }

    // Keep the original keys for the first field. Only colors, never terms, are persisted.
    private static func key(_ slot: Int, current: Bool) -> String {
        let suffix = current ? "CurrentColor" : "MatchColor"
        return slot == 0 ? "Docklark.Search." + suffix : "Docklark.Search.\(slot)." + suffix
    }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
        for slot in values.indices {
            func read(_ current: Bool, fallback: UInt32) -> UInt32 {
                guard let value = defaults.object(forKey: Self.key(slot, current: current)) as? NSNumber,
                      value.int64Value >= 0, value.int64Value <= 0xFFFFFF else { return fallback }
                return value.uint32Value
            }
            values[slot] = (read(false, fallback: Self.presets[slot].match), read(true, fallback: Self.presets[slot].current))
        }
    }
    static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    private static func foreground(_ rgb: UInt32) -> UInt32 {
        func linear(_ component: UInt32) -> Double {
            let c = Double(component) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear((rgb >> 16) & 255) + 0.7152 * linear((rgb >> 8) & 255) + 0.0722 * linear(rgb & 255)
        return luminance > 0.179 ? 0 : 0xFFFFFF
    }
    var palette: TerminalSearchPalette { palette(for: 0) }
    func palette(for slot: Int) -> TerminalSearchPalette {
        let pair = values[slot]
        return TerminalSearchPalette(matchBackground: pair.match, currentBackground: pair.current,
                                     matchForeground: Self.foreground(pair.match), currentForeground: Self.foreground(pair.current))
    }
    func set(_ color: NSColor, current: Bool, slot: Int = 0) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return }
        func byte(_ component: CGFloat) -> UInt32 {
            guard component.isFinite else { return 0 }
            return UInt32((min(1, max(0, component)) * 255).rounded())
        }
        let value = byte(rgb.redComponent) << 16 | byte(rgb.greenComponent) << 8 | byte(rgb.blueComponent)
        if current { values[slot].current = value } else { values[slot].match = value }
        save(slot)
    }
    func restoreDefaults(slot: Int = 0) { values[slot] = Self.presets[slot]; save(slot) }
    private func save(_ slot: Int) {
        defaults.set(Int(values[slot].match), forKey: Self.key(slot, current: false))
        defaults.set(Int(values[slot].current), forKey: Self.key(slot, current: true))
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}
