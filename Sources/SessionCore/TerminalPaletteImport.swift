import Foundation

public enum TerminalPaletteImport {
    public typealias RGBConverter = (String, Double, Double, Double) throws -> (Double, Double, Double)
    public static func read(_ data: Data, name: String, iterm: Bool, converter: RGBConverter? = nil) throws
        -> TerminalPalette
    {
        guard data.count <= 1024 * 1024 else { throw ConfigurationError("主题文件超过 1 MiB") }
        if !iterm {
            let value = try JSONDecoder().decode(TerminalPalette.self, from: data)
            try value.validate()
            return value.copied(name: value.name)
        }
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ConfigurationError("无效的 iTerm 配色文件")
        }
        func color(_ key: String, fallback: UInt32? = nil) throws -> UInt32 {
            guard let item = plist[key] as? [String: Any] else {
                if let fallback { return fallback }
                throw ConfigurationError("主题缺少颜色：" + key)
            }
            let keys = ["Red Component", "Green Component", "Blue Component"]
            let channels = try keys.map { component -> Double in
                guard let value = item[component] as? Double, value.isFinite, (0...1).contains(value) else {
                    throw ConfigurationError("无效颜色：" + key)
                }
                return value
            }
            let space = item["Color Space"] as? String ?? "Calibrated"
            let converted: (Double, Double, Double)
            if space == "sRGB" {
                converted = (channels[0], channels[1], channels[2])
            } else {
                guard let converter else {
                    throw ConfigurationError("需要颜色空间转换 / Color-space conversion required: " + space)
                }
                converted = try converter(space, channels[0], channels[1], channels[2])
            }
            var result: UInt32 = 0
            for value in [converted.0, converted.1, converted.2] {
                guard value.isFinite, (0...1).contains(value) else {
                    throw ConfigurationError("无效转换结果 / Invalid converted color")
                }
                result = (result << 8) | UInt32((value * 255).rounded())
            }
            return result
        }
        let foreground = try color("Foreground Color")
        let background = try color("Background Color")
        let value = try TerminalPalette(
            id: "custom." + UUID().uuidString.lowercased(), name: name,
            foreground: foreground, background: background, ansi: (0..<16).map { try color("Ansi \($0) Color") },
            cursor: color("Cursor Color", fallback: foreground),
            cursorText: color("Cursor Text Color", fallback: background),
            selectionForeground: color("Selected Text Color", fallback: foreground),
            selectionBackground: color("Selection Color", fallback: foreground ^ 0x808080))
        try value.validate()
        return value
    }
}
