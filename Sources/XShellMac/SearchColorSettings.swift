import AppKit
import SwiftTerm

@MainActor
final class SearchColorSettings: NSObject {
    static let shared = SearchColorSettings()
    static let changed = Notification.Name("Docklark.SearchColorsChanged")
    static let defaultMatch: UInt32 = 0xFFD54F
    static let defaultCurrent: UInt32 = 0x00A6B2
    private let defaults: UserDefaults
    private(set) var matchRGB: UInt32
    private(set) var currentRGB: UInt32
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func read(_ key: String, fallback: UInt32) -> UInt32 {
            guard let value = defaults.object(forKey: key) as? NSNumber, value.int64Value >= 0, value.int64Value <= 0xFFFFFF else { return fallback }
            return value.uint32Value
        }
        matchRGB = read("Docklark.Search.MatchColor", fallback: Self.defaultMatch)
        currentRGB = read("Docklark.Search.CurrentColor", fallback: Self.defaultCurrent)
        super.init()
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
    var palette: TerminalSearchPalette {
        TerminalSearchPalette(matchBackground: matchRGB, currentBackground: currentRGB,
                              matchForeground: Self.foreground(matchRGB), currentForeground: Self.foreground(currentRGB))
    }
    func set(_ color: NSColor, current: Bool) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return }
        func byte(_ component: CGFloat) -> UInt32 {
            guard component.isFinite else { return 0 }
            return UInt32((min(1, max(0, component)) * 255).rounded())
        }
        let value = byte(rgb.redComponent) << 16 | byte(rgb.greenComponent) << 8 | byte(rgb.blueComponent)
        if current { currentRGB = value } else { matchRGB = value }; save()
    }
    func restoreDefaults() { matchRGB = Self.defaultMatch; currentRGB = Self.defaultCurrent; save() }
    private func save() {
        defaults.set(Int(matchRGB), forKey: "Docklark.Search.MatchColor")
        defaults.set(Int(currentRGB), forKey: "Docklark.Search.CurrentColor")
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}
