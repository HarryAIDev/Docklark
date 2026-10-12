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
}
