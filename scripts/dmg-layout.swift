// Packaging only: edit the six-record committed template without reallocating its B-tree.
// No Python packages, network, Finder Apple Events, or changes to the user's preferences.
import Foundation
#if os(macOS)
import AppKit
#endif

struct LayoutError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw LayoutError(message: message) }
}
struct InstallerLayout: Decodable {
    let window: [Int], backgroundSize: [Int], app: [Int], applications: [Int]
    let iconSize: Int, textSize: Int, backgroundFile: String
    init(_ path: String) throws {
        self = try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        try require(window == [720, 480] && backgroundSize == [720, 440] &&
                    app == [180, 240] && applications == [540, 240] &&
                    iconSize == 112 && textSize == 15 && backgroundFile == ".background/installer.tiff",
                    "Installer geometry changed: update the artwork and layout tests together.")
    }
    var bounds: String { "{{200, 180}, {\(window[0]), \(window[1])}}" }
}
func word(_ value: Int) -> Data {
    var value = UInt32(value).bigEndian
    return withUnsafeBytes(of: &value) { Data($0) }
}
struct Cursor {
    let data: Data
    var offset = 0
    mutating func take(_ count: Int) throws -> Data {
        try require(count >= 0 && offset >= 0 && offset <= data.count && count <= data.count - offset, "Truncated Finder template.")
        defer { offset += count }
        return Data(data[offset..<(offset + count)])
    }
    mutating func number() throws -> Int { try take(4).reduce(0) { ($0 << 8) | Int($1) } }
    mutating func tag() throws -> String { String(decoding: try take(4), as: UTF8.self) }
}
struct FinderRecord {
    let filename: String, code: String, type: String
    var value: Data
    var key: String { filename + ":" + code }
    var encoded: Data {
        let name = filename.data(using: .utf16BigEndian)!
        return word(name.count / 2) + name + Data(code.utf8) + Data(type.utf8) +
            (type == "blob" ? word(value.count) : Data()) + value
    }
    func plist() throws -> [String: Any] {
        guard let result = try PropertyListSerialization.propertyList(from: value, format: nil) as? [String: Any] else {
            throw LayoutError(message: "Invalid Finder property list: \(key)")
        }
        return result
    }
    mutating func setPlist(_ value: [String: Any]) throws {
        self.value = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
    }
}
struct FinderTemplate {
    private var original: Data
    private let nodeOffset: Int, capacity: Int
    var records: [FinderRecord] = []
    init(_ data: Data) throws {
        original = data
        var header = Cursor(data: data)
        try require(try header.number() == 1 && header.tag() == "Bud1", "Invalid Finder template header.")
        let allocatorOffset = try header.number()
        _ = try header.number()
        try require(try header.number() == allocatorOffset, "Inconsistent Finder allocator.")
        var allocator = Cursor(data: data, offset: allocatorOffset + 4)
        let count = try allocator.number(); _ = try allocator.number()
        try require(count == 3, "Expected the committed three-block Finder template.")
        var blocks: [(offset: Int, size: Int)] = []
        for _ in 0..<count {
            let address = try allocator.number()
            blocks.append((offset: (address & ~31) + 4, size: 1 << (address & 31)))
        }
        var tree = Cursor(data: data, offset: blocks[1].offset)
        let root = try tree.number(), levels = try tree.number(), recordCount = try tree.number(), nodes = try tree.number()
        _ = try tree.number()
        try require(root == 2 && levels == 0 && recordCount == 6 && nodes == 1, "Expected a single six-record Finder leaf.")
        nodeOffset = blocks[root].offset; capacity = min(blocks[root].size, 4096)
        try require(nodeOffset >= 0 && nodeOffset <= data.count && capacity <= data.count - nodeOffset, "Finder block is out of bounds.")
        var node = Cursor(data: Data(data[nodeOffset..<(nodeOffset + capacity)]))
        try require(try node.number() == 0 && node.number() == 6, "Unexpected Finder leaf header.")
        for _ in 0..<6 {
            let length = try node.number()
            try require(length <= 1024, "Finder filename too long.")
            guard let name = String(data: try node.take(length * 2), encoding: .utf16BigEndian) else {
                throw LayoutError(message: "Invalid Finder filename.")
            }
            let code = try node.tag(), type = try node.tag()
            try require(["blob", "long", "type"].contains(type), "Unsupported Finder template record type.")
            let size = type == "blob" ? try node.number() : 4
            records.append(FinderRecord(filename: name, code: code, type: type, value: try node.take(size)))
        }
        try require(Set(records.map(\.key)) == Set([".:bwsp", ".:icvl", ".:icvp", ".:vSrn", "Applications:Iloc", "Docklark.app:Iloc"]),
                    "Finder template records changed.")
    }
    mutating func configure(_ layout: InstallerLayout, alias: Data) throws {
        try require(alias.count >= 150 && alias.count <= 2048, "Invalid or oversized background alias.")
        for index in records.indices {
            switch records[index].key {
            case ".:bwsp":
                var value = try records[index].plist()
                value["WindowBounds"] = layout.bounds
                for key in ["ShowStatusBar", "ShowTabView", "ShowToolbar", "ShowPathbar", "ShowSidebar", "ContainerShowSidebar"] { value[key] = false }
                try records[index].setPlist(value)
            case ".:icvp":
                var value = try records[index].plist()
                value["backgroundType"] = 2; value["backgroundImageAlias"] = alias
                value["iconSize"] = Double(layout.iconSize); value["textSize"] = Double(layout.textSize)
                value["arrangeBy"] = "none"; value["labelOnBottom"] = true
                value["scrollPositionX"] = 0.0; value["scrollPositionY"] = 0.0
                try records[index].setPlist(value)
            case "Docklark.app:Iloc", "Applications:Iloc":
                let point = records[index].filename == "Docklark.app" ? layout.app : layout.applications
                records[index].value = word(point[0]) + word(point[1]) + word(0xFFFFFFFF) + word(0xFFFF0000)
            default: break
            }
        }
    }
    func encoded() throws -> Data {
        let payload = word(0) + word(records.count) + records.reduce(Data()) { $0 + $1.encoded }
        try require(payload.count <= capacity, "Finder template leaf capacity exceeded.")
        var result = original
        result.replaceSubrange(nodeOffset..<(nodeOffset + capacity), with: payload + Data(repeating: 0, count: capacity - payload.count))
        return result
    }
    func verify(_ layout: InstallerLayout) throws -> Data {
        var alias = Data()
        for record in records {
            switch record.key {
            case ".:bwsp":
                let value = try record.plist()
                try require(value["WindowBounds"] as? String == layout.bounds, "Wrong installer window size.")
                for key in ["ShowStatusBar", "ShowToolbar", "ShowPathbar", "ShowSidebar"] {
                    try require(value[key] as? Bool == false, "Unexpected Finder chrome: \(key)")
                }
            case ".:icvp":
                let value = try record.plist()
                try require(value["backgroundType"] as? Int == 2 && value["iconSize"] as? Double == Double(layout.iconSize) &&
                            value["textSize"] as? Double == Double(layout.textSize) && value["arrangeBy"] as? String == "none",
                            "Invalid Finder icon/background settings.")
                alias = value["backgroundImageAlias"] as? Data ?? Data()
            case "Docklark.app:Iloc", "Applications:Iloc":
                var point = Cursor(data: record.value)
                let expected = record.filename == "Docklark.app" ? layout.app : layout.applications
                try require(try point.number() == expected[0] && point.number() == expected[1], "Wrong icon position.")
            default: break
            }
        }
        try require(alias.count >= 150 && alias.count <= 2048, "Missing background alias.")
        return alias
    }
}

func selfTest(_ layout: InstallerLayout, template: Data) throws {
    var store = try FinderTemplate(template)
    let first = Data((0..<512).map { UInt8($0 % 256) })
    try store.configure(layout, alias: first)
    let encoded = try store.encoded()
    try require(encoded.count == template.count, "Template allocation changed.")
    try require(try FinderTemplate(encoded).verify(layout) == first, "Finder round trip failed.")
    try store.configure(layout, alias: Data(repeating: 0x71, count: 150))
    try require(try FinderTemplate(store.encoded()).verify(layout).count == 150, "Old alias bytes survived replacement.")
    func rejects(_ body: () throws -> Void) throws {
        do { try body() } catch { return }
        throw LayoutError(message: "Malformed Finder input was accepted.")
    }
    for length in [0, 4, 20, 2048, 8200] { try rejects { _ = try FinderTemplate(template.prefix(length)) } }
    var invalid = template; invalid[4] = 0
    try rejects { _ = try FinderTemplate(invalid) }
    try rejects { try store.configure(layout, alias: Data(repeating: 1, count: 4096)) }
    store.records[0].value = Data(repeating: 1, count: 5000)
    try rejects { _ = try store.encoded() }
    print("PASS Finder layout: round trip, exact geometry, binary alias replacement, unchanged allocation, malformed inputs and size limits.")
}

#if os(macOS)
@MainActor
func render(_ layout: InstallerLayout, output: URL, preview: URL) throws {
    let size = NSSize(width: CGFloat(layout.backgroundSize[0]), height: CGFloat(layout.backgroundSize[1]))
    func color(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    var representations: [NSBitmapImageRep] = []
    for scale in [1, 2] {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
            pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw LayoutError(message: "Cannot create installer artwork.") }
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        let cg = context.cgContext
        cg.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        cg.translateBy(x: 0, y: size.height); cg.scaleBy(x: 1, y: -1)
        func fill(_ rect: NSRect, _ hex: Int, radius: CGFloat = 0) {
            color(hex).setFill(); NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        func text(_ value: String, _ rect: NSRect, _ font: NSFont, _ hex: Int, centered: Bool = false) {
            let paragraph = NSMutableParagraphStyle(); paragraph.alignment = centered ? .center : .left
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color(hex), .paragraphStyle: paragraph]
            // AppKit text uses a flipped graphics context; preserve the native glyph orientation.
            let flipped = NSGraphicsContext(cgContext: cg, flipped: true)
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = flipped
            (value as NSString).draw(in: rect, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }
        fill(NSRect(origin: .zero, size: size), 0xF4F7F0)
        fill(NSRect(x: 0, y: 0, width: 720, height: 122), 0x182820)
        fill(NSRect(x: 36, y: 26, width: 4, height: 16), 0xC7EE8A, radius: 2)
        text("DOCKLARK", NSRect(x: 50, y: 23, width: 200, height: 22), .systemFont(ofSize: 15, weight: .bold), 0xC7EE8A)
        text("Your next session starts here.", NSRect(x: 36, y: 57, width: 650, height: 42), .systemFont(ofSize: 30, weight: .semibold), 0xF4F7F0)
        text("SSH WORKSPACE FOR MAC", NSRect(x: 428, y: 27, width: 256, height: 20), .monospacedSystemFont(ofSize: 10, weight: .medium), 0xA5B6A5)
        text("Drag Docklark to Applications to install.", NSRect(x: 36, y: 141, width: 648, height: 28), .systemFont(ofSize: 18, weight: .medium), 0x21362A, centered: true)
        // Finder draws the only real, draggable icons and labels over these empty pads.
        for x in [CGFloat(layout.app[0]), CGFloat(layout.applications[0])] {
            fill(NSRect(x: x - 82, y: 180, width: 164, height: 158), 0xE6EDDE, radius: 24)
        }
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 303, y: 240)); arrow.line(to: NSPoint(x: 411, y: 240))
        arrow.move(to: NSPoint(x: 395, y: 224)); arrow.line(to: NSPoint(x: 411, y: 240)); arrow.line(to: NSPoint(x: 395, y: 256))
        color(0x4A7150).setStroke(); arrow.lineWidth = 4; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round; arrow.stroke()
        text("DRAG TO INSTALL", NSRect(x: 276, y: 275, width: 168, height: 20), .monospacedSystemFont(ofSize: 10, weight: .semibold), 0x506B51, centered: true)
        text("Then open Docklark from Applications.", NSRect(x: 36, y: 350, width: 648, height: 23), .systemFont(ofSize: 14), 0x506351, centered: true)
        fill(NSRect(x: 36, y: 393, width: 648, height: 1), 0xDCE4D5)
        text("LOCAL TERMINAL  /  SSH  /  FILE TRANSFER", NSRect(x: 36, y: 407, width: 475, height: 18), .monospacedSystemFont(ofSize: 9, weight: .medium), 0x71816B)
        text("docklark.com", NSRect(x: 579, y: 404, width: 110, height: 22), .systemFont(ofSize: 12, weight: .medium), 0x35523B)
        NSGraphicsContext.restoreGraphicsState()
        representations.append(bitmap)
    }
    guard let tiff = NSBitmapImageRep.representationOfImageReps(in: representations, using: .tiff, properties: [:]),
          let png = representations.last?.representation(using: .png, properties: [:]) else { throw LayoutError(message: "Cannot encode installer artwork.") }
    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: preview.deletingLastPathComponent(), withIntermediateDirectories: true)
    try tiff.write(to: output); try png.write(to: preview)
    try inspectImage(output, layout: layout)
}
func inspectImage(_ url: URL, layout: InstallerLayout) throws {
    let reps = NSBitmapImageRep.imageReps(with: try Data(contentsOf: url)).compactMap { $0 as? NSBitmapImageRep }
    try require(reps.count == 2, "Installer background must include 1x and 2x TIFF representations.")
    for (rep, scale) in zip(reps.sorted { $0.pixelsWide < $1.pixelsWide }, [1, 2]) {
        try require(rep.pixelsWide == layout.backgroundSize[0] * scale && rep.pixelsHigh == layout.backgroundSize[1] * scale &&
                    abs(rep.size.width - Double(layout.backgroundSize[0])) < 1 && abs(rep.size.height - Double(layout.backgroundSize[1])) < 1,
                    "Incorrect installer background resolution or point size.")
    }
    print("PASS installer artwork: 720x440 points, 1x and Retina 2x representations.")
}
#endif

do {
    let args = CommandLine.arguments
    try require(args.count >= 4, "Usage: dmg-layout self-test|configure|verify|render|image MANIFEST INPUT [OUTPUT]")
    let layout = try InstallerLayout(args[2]), input = URL(fileURLWithPath: args[3])
    switch args[1] {
    case "self-test": try selfTest(layout, template: Data(contentsOf: input))
    case "configure":
        try require(args.count == 5, "configure requires an alias file")
        var store = try FinderTemplate(Data(contentsOf: input))
        try store.configure(layout, alias: Data(contentsOf: URL(fileURLWithPath: args[4])))
        let data = try store.encoded(); _ = try FinderTemplate(data).verify(layout)
        try data.write(to: input, options: .atomic)
    case "verify":
        try require(args.count == 5, "verify requires an alias output file")
        let alias = try FinderTemplate(Data(contentsOf: input)).verify(layout)
        try alias.write(to: URL(fileURLWithPath: args[4]))
        print("PASS final Finder metadata: English artwork reference, window bounds, app/Applications coordinates and icon view.")
    #if os(macOS)
    case "render":
        try require(args.count == 5, "render requires a preview output file")
        try render(layout, output: input, preview: URL(fileURLWithPath: args[4]))
    case "image": try inspectImage(input, layout: layout)
    #endif
    default: throw LayoutError(message: "Unknown dmg-layout command.")
    }
} catch {
    FileHandle.standardError.write(Data("DMG layout: \(error.localizedDescription)\n".utf8))
    exit(1)
}
