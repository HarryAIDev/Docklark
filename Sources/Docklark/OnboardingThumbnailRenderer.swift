import AppKit
import SessionCore
import SwiftTerm

/// Snapshots of the real workspace, with an isolated catalog and an offline session.
/// No user data, credential lookup, Shell or SSH connection is used for these cards.
@MainActor
enum OnboardingThumbnailRenderer {
    static func render() async -> [AppearanceSettings.Mode: NSImage] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkSetupPreview-\(UUID())")
        let domain = "Docklark.SetupPreview." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: domain) else { return [:] }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: PreviewPasswords())
        let colors = TerminalColorSettings(defaults: defaults); colors.configure(store: store)
        let workspace = SessionWindowController(store: store, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), showsStartPage: false, colors: colors,
            opacity: WindowOpacitySettings(defaults: defaults), viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        defer {
            workspace.window?.close()
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(defaults: defaults), store: store,
            windows: { [] }, newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        workspace.installCommandToolbar(menus: menus)
        let profile = ConnectionProfile(name: "demo@docklark", host: "demo.example.invalid", username: "demo")
        workspace.open(profile, startImmediately: false)
        workspace.selected?.terminal.suspendsRenderingWhenNotVisible = false
        workspace.selected?.terminal.font = .monospacedSystemFont(ofSize: 23, weight: .regular)
        workspace.selected?.terminal.feed(text: "\r\n  \u{1b}[32mdemo@docklark\u{1b}[0m:~ $\r\n\r\n  Docklark SSH Workspace\r\n  \u{1b}[36mWelcome aboard.\u{1b}[0m\r\n")
        var images: [AppearanceSettings.Mode: NSImage] = [:]
        for mode in [AppearanceSettings.Mode.light, .dark] {
            guard !Task.isCancelled, let window = workspace.window, let view = window.contentView else { break }
            window.appearance = NSAppearance(named: mode == .dark ? .darkAqua : .aqua)
            if let terminal = workspace.selected?.terminal {
                TerminalPaletteAppearance.apply(TerminalPalette.resolve(id: mode == .dark ? TerminalPalette.darkID : TerminalPalette.lightID), to: terminal)
            }
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(120))
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let snapshot = NSImage(size: view.bounds.size); snapshot.addRepresentation(bitmap)
            let terminalImage = workspace.selected.flatMap { captureTerminal($0.terminal) }
            let terminalRect = workspace.selected?.terminal.convert(workspace.selected!.terminal.bounds, to: view) ?? .zero
            // Flatten transparency against the native appearance before scaling the thumbnail.
            let background = SearchColorSettings.color(mode == .dark ? 0x242424 : 0xF2F2F2)
            images[mode] = NSImage(size: NSSize(width: 396, height: 254), flipped: false) { rect in
                background.setFill(); rect.fill(); snapshot.draw(in: rect)
                let scaleX = rect.width / snapshot.size.width, scaleY = rect.height / snapshot.size.height
                terminalImage?.draw(in: NSRect(x: terminalRect.minX * scaleX, y: terminalRect.minY * scaleY,
                    width: terminalRect.width * scaleX, height: terminalRect.height * scaleY))
                return true
            }
        }
        if let light = images[.light], let dark = images[.dark] {
            images[.system] = NSImage(size: light.size, flipped: false) { rect in
                light.draw(in: rect)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: NSRect(x: rect.midX, y: 0, width: rect.width / 2, height: rect.height)).addClip()
                dark.draw(in: rect); NSGraphicsContext.restoreGraphicsState(); return true
            }
        }
        return images
    }
    /// Draw the terminal in its own graphics context, independent of AppKit label caches.
    static func captureTerminal(_ terminal: TerminalView) -> NSImage? {
        let size = terminal.bounds.size
        guard size.width > 0, size.height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        terminal.nativeBackgroundColor.setFill(); terminal.bounds.fill()
        context.cgContext.textMatrix = .identity; context.cgContext.textPosition = .zero
        terminal.draw(terminal.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size); image.addRepresentation(bitmap); return image
    }
    private final class PreviewPasswords: PasswordVault {
        func password(account: String) throws -> String? { nil }
        func save(_ password: String, account: String) throws {}
        func remove(account: String) throws {}
    }
}
