import AppKit
import XCTest
@testable import XShellMac

@MainActor
final class AdaptiveIconTests: XCTestCase {
    func testArtworkMatchesWebsiteVariantsAndIsCached() throws {
        let provider = ApplicationIconProvider()
        let light = try XCTUnwrap(NSAppearance(named: .aqua)), dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        XCTAssertEqual(ApplicationIconProvider.resourceName(for: light), "Docklark-light")
        XCTAssertEqual(ApplicationIconProvider.resourceName(for: dark), "Docklark-dark")
        let a = try XCTUnwrap(provider.image(for: light)), b = try XCTUnwrap(provider.image(for: dark))
        XCTAssertTrue(a === provider.image(for: light))
        XCTAssertTrue(b === provider.image(for: dark))
        XCTAssertNotEqual(a.tiffRepresentation, b.tiffRepresentation)
        XCTAssertEqual(a.size, NSSize(width: 256, height: 256))
        if let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] {
            let output = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            for (name, image) in [("icon-light.png", a), ("icon-dark.png", b)] {
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name))
            }
        }
    }
    func testChangingThemeUpdatesDockWithoutMutatingArtwork() throws {
        let app = NSApplication.shared, previousAppearance = app.appearance, previousIcon = app.applicationIconImage
        let domain = "DocklarkIconTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let provider = ApplicationIconProvider()
        do {
            let settings = AppearanceSettings(defaults: defaults, icons: provider)
            settings.apply(.light)
            let light = try XCTUnwrap(app.applicationIconImage?.tiffRepresentation)
            settings.apply(.dark)
            let dark = try XCTUnwrap(app.applicationIconImage?.tiffRepresentation)
            XCTAssertNotEqual(light, dark)
            settings.apply(.system)
            XCTAssertNil(app.appearance)
        }
        app.appearance = previousAppearance; app.applicationIconImage = previousIcon
        defaults.removePersistentDomain(forName: domain)
    }
    func testVectorRenderDimensionsAndInputLimit() throws {
        let image = try XCTUnwrap(BrandArtwork.image(dark: false))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        XCTAssertEqual(bitmap.pixelsWide, 1024); XCTAssertEqual(bitmap.pixelsHigh, 1024)
        XCTAssertNil(BrandArtwork.image(dark: false, pixels: 0))
        XCTAssertNil(BrandArtwork.image(dark: false, pixels: 4096))
    }
    func testArtworkHasCenteredMacOSBoundsAndTransparentPadding() throws {
        for pixels in [16, 32, 64, 128, 256, 512, 1024, 2048] {
            let image = try XCTUnwrap(BrandArtwork.image(dark: false, pixels: pixels))
            let alpha = try alphaMask(of: image)
            XCTAssertEqual(alpha.count, pixels * pixels)
            var minX = pixels, minY = pixels, maxX = -1, maxY = -1
            for (index, value) in alpha.enumerated() where value > 0 {
                let x = index % pixels, y = index / pixels
                minX = min(minX, x); minY = min(minY, y)
                maxX = max(maxX, x); maxY = max(maxY, y)
            }
            // At 1024 px the visible body is 824 px with 100 px of clear space per side.
            // Fractional boundaries at smaller sizes may cover the adjacent pixel.
            let margin = Int((Double(pixels) * 100 / 1024).rounded(.down))
            XCTAssertEqual(minX, margin, "Left padding at \(pixels) px")
            XCTAssertEqual(minY, margin, "Top padding at \(pixels) px")
            XCTAssertEqual(pixels - maxX - 1, margin, "Right padding at \(pixels) px")
            XCTAssertEqual(pixels - maxY - 1, margin, "Bottom padding at \(pixels) px")
            XCTAssertEqual(maxX - minX + 1, pixels - 2 * margin, "Body width at \(pixels) px")
            XCTAssertEqual(maxY - minY + 1, pixels - 2 * margin, "Body height at \(pixels) px")
        }
    }
    func testLightAndDarkArtworkHaveIdenticalAlphaMasks() throws {
        for pixels in [16, 32, 128, 256, 512, 1024] {
            let light = try XCTUnwrap(BrandArtwork.image(dark: false, pixels: pixels))
            let dark = try XCTUnwrap(BrandArtwork.image(dark: true, pixels: pixels))
            let lightAlpha = try alphaMask(of: light), darkAlpha = try alphaMask(of: dark)
            XCTAssertTrue(lightAlpha == darkAlpha, "Theme changes must preserve the silhouette at \(pixels) px")
        }
    }
    private func alphaMask(of image: NSImage) throws -> [UInt8] {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        let cgImage = try XCTUnwrap(bitmap.cgImage)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: cgImage.width, height: cgImage.height,
                                            bitsPerComponent: 8, bytesPerRow: cgImage.width * 4,
                                            space: colorSpace,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                                | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return stride(from: 3, to: cgImage.width * cgImage.height * 4, by: 4).map { bytes[$0] }
    }
}
