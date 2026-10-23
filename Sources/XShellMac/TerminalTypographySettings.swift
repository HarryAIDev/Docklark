import AppKit

@MainActor
final class TerminalTypographySettings {
    static let shared = TerminalTypographySettings()
    private let defaults: UserDefaults
    private let terminals = NSHashTable<DocklarkTerminalView>.weakObjects()
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    var font: NSFont {
        let size = defaults.double(forKey: "Docklark.TerminalFontSize")
        let pointSize = (8...48).contains(size) ? size : 14
        if let name = defaults.string(forKey: "Docklark.TerminalFontName"),
            let font = NSFont(name: name, size: pointSize), font.isFixedPitch
        {
            return font
        }
        return .monospacedSystemFont(ofSize: pointSize, weight: .regular)
    }
    func register(_ terminal: DocklarkTerminalView) {
        terminals.add(terminal)
        terminal.font = font
    }
    @discardableResult
    func apply(_ font: NSFont, selected: DocklarkTerminalView?) -> Bool {
        guard font.isFixedPitch, (8...48).contains(font.pointSize) else { return false }
        let previous = self.font
        defaults.set(font.fontName, forKey: "Docklark.TerminalFontName")
        defaults.set(font.pointSize, forKey: "Docklark.TerminalFontSize")
        for terminal in terminals.allObjects where terminal.font == previous || terminal === selected {
            terminal.font = font
        }
        selected?.font = font
        return true
    }
}
