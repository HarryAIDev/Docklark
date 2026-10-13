import AppKit

/// Website geometry and sRGB palette (pinned in Resources/Brand), inset for macOS icon spacing.
/// Shared by the runtime Dock icon and the build-time PNG/ICNS exporter; no network or bundle writes.
@MainActor
enum BrandArtwork {
    static func image(dark: Bool, pixels: Int = 1024) -> NSImage? {
        guard (16...2048).contains(pixels),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                      bytesPerRow: pixels * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let background: [CGFloat] = dark ? [237, 240, 232] : [24, 35, 31]
        let foreground: [CGFloat] = dark ? [20, 32, 21] : [212, 239, 135]
        // Match the native macOS icon footprint: 824 px centered on a 1024 px canvas.
        // Apply the inset to the whole website artwork; the native .icon gets its own system mask.
        let inset = CGFloat(pixels) * 100 / 1024
        let artworkSize = CGFloat(pixels) - 2 * inset
        context.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        context.translateBy(x: inset, y: CGFloat(pixels) - inset)
        context.scaleBy(x: artworkSize / 40, y: -artworkSize / 40)
        context.setFillColor(CGColor(colorSpace: colorSpace, components: background.map { $0 / 255 } + [1])!)
        context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 40, height: 40),
                              cornerWidth: 12, cornerHeight: 12, transform: nil))
        context.fillPath()
        let color = CGColor(colorSpace: colorSpace, components: foreground.map { $0 / 255 } + [1])!
        context.setStrokeColor(color); context.setFillColor(color)
        context.setLineWidth(3); context.setLineCap(.round); context.setLineJoin(.round)
        // Website SVG: m10 12 9 8-9 8m12-1h9
        context.move(to: CGPoint(x: 10, y: 12)); context.addLine(to: CGPoint(x: 19, y: 20))
        context.addLine(to: CGPoint(x: 10, y: 28))
        context.move(to: CGPoint(x: 22, y: 27)); context.addLine(to: CGPoint(x: 31, y: 27)); context.strokePath()
        // Website SVG: m24 10 7 5-7 2
        context.move(to: CGPoint(x: 24, y: 10)); context.addLine(to: CGPoint(x: 31, y: 15))
        context.addLine(to: CGPoint(x: 24, y: 17)); context.closePath(); context.fillPath()
        guard let cgImage = context.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 256, height: 256))
    }
}
