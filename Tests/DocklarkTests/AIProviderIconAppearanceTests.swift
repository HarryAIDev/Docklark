import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AIProviderIconAppearanceTests: XCTestCase {
    private let brands = AIProviderPreset.all.map(\.id) + ["codex", "unknown-brand"]
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        return bitmap
    }
    private func visiblePixels(_ view: NSView) throws -> Int {
        let image = try bitmap(view)
        var background = NSColor.white
        view.effectiveAppearance.performAsCurrentDrawingAppearance { background = NSColor.textBackgroundColor.usingColorSpace(.sRGB)! }
        let backgroundLight = (background.redComponent + background.greenComponent + background.blueComponent) / 3
        var count = 0
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                // Native disabled images can be mostly transparent. Measure
                // their contrast after compositing over the actual background.
                let light = (c.redComponent + c.greenComponent + c.blueComponent) / 3 * c.alphaComponent + backgroundLight * (1 - c.alphaComponent)
                if abs(light - backgroundLight) > 0.08 { count += 1 }
            }
        }
        return count
    }
    func testAllRetainedIconsDrawWithContrastAfterRepeatedThemeChanges() async throws {
        _ = NSApplication.shared
        let original = NSApp.appearance; NSApp.appearance = NSAppearance(named: .darkAqua)
        defer { NSApp.appearance = original }
        let root = ProviderIconTestSurface(frame: NSRect(x: 0, y: 0, width: 520, height: CGFloat(brands.count) * 46 + 34))
        var controls: [(String, NSButton, NSButton, AIProviderBrandView, NSImage)] = []
        for (index, brand) in brands.enumerated() {
            // Images are created once while the app is dark, just like a menu
            // whose signature does not change when switching appearance.
            let image = try XCTUnwrap(AIProviderBrandView.icon(brand))
            let y = 8 + CGFloat(index) * 46
            let label = NSTextField(labelWithString: brand); label.frame = NSRect(x: 12, y: y + 10, width: 150, height: 18); root.addSubview(label)
            let active = NSButton(frame: NSRect(x: 170, y: y, width: 40, height: 40))
            let disabled = NSButton(frame: NSRect(x: 235, y: y, width: 40, height: 40))
            for button in [active, disabled] {
                button.title = ""; button.image = image; button.imagePosition = .imageOnly; button.isBordered = false; button.imageScaling = .scaleNone; root.addSubview(button)
            }
            disabled.isEnabled = false
            let card = AIProviderBrandView(brand, size: 36); card.frame = NSRect(x: 305, y: y + 2, width: 36, height: 36); root.addSubview(card)
            controls.append((brand, active, disabled, card, image))
        }
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "供应商图标主题回归"; window.contentView = root; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for (index, name) in [NSAppearance.Name.aqua, .darkAqua, .aqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua].enumerated() {
            window.appearance = NSAppearance(named: name)
            root.needsDisplay = true; root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let dark = name == .darkAqua || name == .accessibilityHighContrastDarkAqua
            for (brand, active, disabled, card, held) in controls {
                XCTAssertTrue(active.image === held); XCTAssertTrue(disabled.image === held, "主题切换不能依赖重建缓存图标")
                XCTAssertGreaterThan(try visiblePixels(active), 8, "\(brand) enabled / \(name)")
                XCTAssertGreaterThan(try visiblePixels(disabled), 8, "\(brand) disabled / \(name)")
                XCTAssertGreaterThan(try visiblePixels(card), 8, "\(brand) card / \(name)")
            }
            if let directory = UITestEvidence.directory {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try XCTUnwrap(try bitmap(root).representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("all-provider-icons-\(index)-\(dark ? "dark" : "light").png"))
            }
        }
    }
    func testExistingModelMenuKeepsEveryBrandImageWhenThemeChanges() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AIIconMenu-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = NSApp.appearance; NSApp.appearance = NSAppearance(named: .darkAqua); defer { NSApp.appearance = old }
        let store = AIStore(directory: directory.appendingPathComponent("AI"), vault: TestAIVault())
        for preset in AIProviderPreset.all {
            var provider = AIProviderConfiguration(name: preset.title, kind: preset.kind); provider.brandID = preset.id; provider.baseURL = preset.baseURL; provider.model = "fixture-model"; provider.authentication = .none
            try await store.save(provider, credentials: .init(), makeDefault: false)
        }
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")), allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        let controller = AIAssistantController(workspace: workspace, store: store)
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 440, height: 720), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller; window.makeKeyAndOrderFront(nil)
        defer { controller.stop(); window.close(); workspace.close() }
        let groups = try XCTUnwrap(controller.providerPicker.menu).items.filter { !$0.isEnabled && !$0.isSeparatorItem }
        XCTAssertEqual(groups.count, AIProviderPreset.all.count)
        let held = try groups.map { try XCTUnwrap($0.image) }
        for name in [NSAppearance.Name.aqua, .darkAqua, .aqua] {
            NSApp.appearance = NSAppearance(named: name); window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            let current = try XCTUnwrap(controller.providerPicker.menu).items.filter { !$0.isEnabled && !$0.isSeparatorItem }
            XCTAssertEqual(current.count, held.count)
            for (item, image) in zip(current, held) { XCTAssertTrue(item.image === image); XCTAssertTrue(image.isTemplate) }
        }
        XCTAssertTrue(controller.providerPicker.isEnabled)
    }
}

@MainActor
private final class ProviderIconTestSurface: NSView {
    override func draw(_ dirtyRect: NSRect) { NSColor.textBackgroundColor.setFill(); bounds.fill() }
}
