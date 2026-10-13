import AppKit

/// Build-only pixel checks. Inspect actool's final ICNS, not just the runtime PNGs.
private struct IconCheckError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
private enum IconShapeCheck {
    private struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ image: CGImage) throws {
            width = image.width; height = image.height
            guard width == height, (128...2048).contains(width),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height,
                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  let data = context.data else {
                throw IconCheckError(message: "Expected a square 128...2048 px icon.")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
        }

        /// Exclude the system's translucent edge/shadow when locating the icon body.
        func bodyBounds() throws -> CGRect {
            var left = width, top = height, right = -1, bottom = -1
            for y in 0..<height {
                for x in 0..<width where bytes[(y * width + x) * 4 + 3] >= 245 {
                    left = min(left, x); right = max(right, x)
                    top = min(top, y); bottom = max(bottom, y)
                }
            }
            guard right > left, bottom > top,
                  right - left >= width / 2, bottom - top >= height / 2 else {
                throw IconCheckError(message: "Icon has no opaque macOS body.")
            }
            return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        }

        func color(at point: CGPoint, in body: CGRect) -> [Double] {
            let x = min(width - 1, max(0, Int(body.minX + body.width * point.x / 40)))
            let y = min(height - 1, max(0, Int(body.minY + body.height * point.y / 40)))
            let offset = (y * width + x) * 4
            let alpha = max(1, Double(bytes[offset + 3]))
            return (0..<3).map { Double(bytes[offset + $0]) / alpha }
        }
    }

    static func verify(_ image: CGImage, name: String) throws {
        let pixels = try Pixels(image), body = try pixels.bodyBounds()
        let background = pixels.color(at: CGPoint(x: 5, y: 20), in: body)
        func distance(_ point: CGPoint) -> Double {
            let color = pixels.color(at: point, in: body)
            return sqrt(zip(color, background).reduce(0) { $0 + pow($1.0 - $1.1, 2) } / 3)
        }
        // These pixels must stay background, even after native layer fill specialization.
        // The old filled/play-button silhouette covers these points.
        for point in [CGPoint(x: 11, y: 20), CGPoint(x: 12.5, y: 20), CGPoint(x: 11, y: 18), CGPoint(x: 11, y: 22)] {
            guard distance(point) < 0.18 else {
                throw IconCheckError(message: "\(name): chevron opening was filled at \(point).")
            }
        }
        // Also reject blank icons, missing branches, underline or lark triangle.
        for point in [CGPoint(x: 13.375, y: 15), CGPoint(x: 16.75, y: 18),
                      CGPoint(x: 16.75, y: 22), CGPoint(x: 13.375, y: 25),
                      CGPoint(x: 25, y: 27), CGPoint(x: 28, y: 27), CGPoint(x: 25, y: 14)] {
            guard distance(point) > 0.35 else {
                throw IconCheckError(message: "\(name): missing terminal/lark foreground at \(point).")
            }
        }
        print("PASS icon silhouette: \(name), \(pixels.width)x\(pixels.height), open chevron / lark / underline.")
    }

    static func image(at url: URL) throws -> CGImage {
        let data = try Data(contentsOf: url)
        guard let bitmap = NSBitmapImageRep(data: data), let image = bitmap.cgImage else {
            throw IconCheckError(message: "Cannot decode icon: \(url.path)")
        }
        return image
    }

    static func selfTest() throws {
        for dark in [false, true] {
            guard let image = BrandArtwork.image(dark: dark), let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff), let cgImage = bitmap.cgImage else {
                throw IconCheckError(message: "Cannot render canonical icon.")
            }
            try verify(cgImage, name: dark ? "canonical dark" : "canonical light")
            // Build an independent bitmap: NSBitmapImageRep may retain a CGImage
            // snapshot obtained before setColor, hiding subsequent mutations.
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let fixture = CGContext(data: nil, width: cgImage.width, height: cgImage.height,
                      bitsPerComponent: 8, bytesPerRow: cgImage.width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
                throw IconCheckError(message: "Cannot create filled-chevron fixture context.")
            }
            fixture.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            let foreground = dark ? CGColor(red: 20.0 / 255, green: 32.0 / 255, blue: 21.0 / 255, alpha: 1)
                                  : CGColor(red: 212.0 / 255, green: 239.0 / 255, blue: 135.0 / 255, alpha: 1)
            fixture.setFillColor(foreground)
            fixture.fill(CGRect(x: 305, y: 485, width: 86, height: 56))
            guard let broken = fixture.makeImage() else { throw IconCheckError(message: "Cannot create filled-chevron fixture.") }
            var rejected = false
            do { try verify(broken, name: "filled-chevron negative control") }
            catch { rejected = true }
            guard rejected else { throw IconCheckError(message: "Filled chevron was not rejected.") }
        }
        print("PASS icon checker rejects filled-chevron fixtures in both appearances.")
    }
}

@main
@MainActor
private struct CheckIcon {
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard !args.isEmpty else { throw IconCheckError(message: "Usage: check-icon --self-test | IMAGE.png ...") }
            if args == ["--self-test"] { try IconShapeCheck.selfTest(); return }
            for path in args {
                let url = URL(fileURLWithPath: path)
                try IconShapeCheck.verify(IconShapeCheck.image(at: url), name: url.lastPathComponent)
            }
        } catch {
            FileHandle.standardError.write(Data("Icon validation failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
