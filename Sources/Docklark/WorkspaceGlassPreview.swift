#if DEBUG
import AppKit
import ScreenCaptureKit

/// An actual second window, so acceptance exercises the WindowServer backdrop
/// rather than an opaque tint on an otherwise empty desktop.
@MainActor
enum WorkspaceGlassPreview {
    static func install(behind foreground: NSWindow) -> NSWindow {
        let backdrop = NSWindow(contentRect: foreground.frame, styleMask: [.borderless],
            backing: .buffered, defer: false)
        backdrop.title = "Docklark · Blur Test Backdrop"
        backdrop.isReleasedWhenClosed = false
        backdrop.contentView = GlassBackdropPattern(frame: NSRect(origin: .zero, size: foreground.frame.size))
        // Keep this independent: child windows can be grouped with the front
        // window and excluded from its WindowServer backdrop sampling.
        backdrop.order(.below, relativeTo: foreground.windowNumber)
        foreground.makeKeyAndOrderFront(nil)
        return backdrop
    }

    /// Capture only this debug app's two owned windows, in their display order.
    static func exportEvidence(foreground: NSWindow, backdrop: NSWindow,
                               settings: WindowOpacitySettings) async throws -> URL {
        let content = try await SCShareableContent.currentProcess
        guard let window = content.windows.first(where: { $0.windowID == UInt32(foreground.windowNumber) }) else {
            throw NSError(domain: "Docklark.GlassPreview", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The isolated preview window is not available for capture."])
        }
        let directory = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("glass-evidence")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ownIDs = Set([foreground, backdrop].map { UInt32($0.windowNumber) })
        let ownWindows = content.windows.filter { ownIDs.contains($0.windowID) }
        guard ownWindows.count == ownIDs.count, backdrop.frame.contains(foreground.frame) else {
            throw NSError(domain: "Docklark.GlassPreview", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "The synthetic backdrop must cover the entire preview window."])
        }
        // Filtered window captures redact the WindowServer blur pass, even when
        // both windows are included. Inspect their actual on-screen composition.
        // This debug-only action never requests screen-recording authorization.
        guard CGPreflightScreenCaptureAccess() else {
            throw NSError(domain: "Docklark.GlassPreview", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Screen capture is not already authorized. No permission was requested."])
        }
        backdrop.order(.below, relativeTo: foreground.windowNumber)
        foreground.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let previous = (settings.enabled, settings.percent, settings.blurEnabled, settings.blurPercent)
        defer { settings.set(enabled: previous.0, percent: previous.1, blurEnabled: previous.2, blurPercent: previous.3) }
        for strength in [0, 50, 90] {
            settings.set(enabled: true, percent: 60, blurEnabled: true, blurPercent: strength)
            foreground.contentView?.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            guard NSApp.isActive, foreground.isKeyWindow, foreground.isVisible, backdrop.isVisible,
                  backdrop.frame.contains(foreground.frame) else {
                throw NSError(domain: "Docklark.GlassPreview", code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "Preview focus changed; comparison capture was cancelled."])
            }
            let image = try await SCScreenshotManager.captureImage(in: window.frame)
            guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw NSError(domain: "Docklark.GlassPreview", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "The compositor returned no screenshot image."])
            }
            try data.write(to: directory.appendingPathComponent("background60-radius-strength\(strength).png"))
        }
        return directory
    }
}

@MainActor
private final class GlassBackdropPattern: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let colors: [NSColor] = [
            NSColor(srgbRed: 0.75, green: 0.88, blue: 1, alpha: 1),
            NSColor(srgbRed: 1, green: 0.86, blue: 0.62, alpha: 1),
            NSColor(srgbRed: 0.75, green: 1, blue: 0.82, alpha: 1),
            NSColor(srgbRed: 1, green: 0.75, blue: 0.82, alpha: 1)
        ]
        for (index, color) in colors.enumerated() {
            color.setFill()
            NSRect(x: CGFloat(index) * bounds.width / 4, y: 0, width: bounds.width / 4, height: bounds.height).fill()
        }
        for (index, y) in stride(from: CGFloat(30), to: bounds.height - 30, by: 72).enumerated() {
            let size: CGFloat = [16, 24, 36, 48][index % 4]
            let text = "BACKGROUND TEXT 0123456789 · 背景文字 ABCDEFG"
            (text as NSString).draw(at: NSPoint(x: 24, y: y), withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: size, weight: .bold),
                .foregroundColor: NSColor.black
            ])
        }
    }
}
#endif
