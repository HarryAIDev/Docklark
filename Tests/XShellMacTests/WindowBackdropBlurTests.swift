import AppKit
import XCTest
@testable import XShellMac

@MainActor
final class WindowBackdropBlurTests: XCTestCase {
    func testRadiusChangesAreBoundedCachedAndClearedBeforeChangingWindows() {
        var calls: [(UInt32, UInt32)] = []
        let backend = WindowBackdropBlur { window, radius in calls.append((window, radius)); return true }
        XCTAssertTrue(backend.apply(windowNumber: 101, radius: 60))
        XCTAssertTrue(backend.apply(windowNumber: 101, radius: 60))
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(backend.apply(windowNumber: 101, radius: 90))
        XCTAssertEqual(calls.last?.1, 90)
        XCTAssertTrue(backend.apply(windowNumber: 102, radius: 999))
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(calls[2].0, 101); XCTAssertEqual(calls[2].1, 0)
        XCTAssertEqual(calls[3].0, 102); XCTAssertEqual(calls[3].1, 120)
        XCTAssertTrue(backend.apply(windowNumber: 102, radius: 120, force: true))
        XCTAssertEqual(calls.count, 5)
        XCTAssertFalse(backend.apply(windowNumber: -1, radius: 100))
        XCTAssertEqual(calls.last?.1, 0); XCTAssertNil(backend.windowID)
        let count = calls.count
        backend.clear(); XCTAssertEqual(calls.count, count)
    }

    func testUnavailableAndFailedBackendsDoNotReportSuccess() {
        let unavailable = WindowBackdropBlur(setter: nil)
        XCTAssertFalse(unavailable.apply(windowNumber: 101, radius: 108))
        let failed = WindowBackdropBlur { _, _ in false }
        XCTAssertFalse(failed.apply(windowNumber: 101, radius: 108))
        XCTAssertNil(failed.appliedRadius)
    }

    func testStrengthChangesActualRadiusWithoutExposingClearBackdrop() throws {
        _ = NSApplication.shared
        let name = "Docklark.BlurRadiusTests.\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var radii: [UInt32] = []
        let backend = WindowBackdropBlur { _, radius in radii.append(radius); return true }
        let root = WorkspaceBackgroundView(frame: NSRect(x: 0, y: 0, width: 400, height: 240), backdropBlur: backend)
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        defer { root.stopBackdropBlur(); window.close() }
        let settings = WindowOpacitySettings(defaults: defaults, reduceTransparency: { false })
        for (strength, radius) in [(25, 30), (50, 60), (90, 108), (100, 120)] {
            settings.set(enabled: true, percent: 60, blurEnabled: true, blurPercent: strength)
            root.apply(settings)
            XCTAssertEqual(radii.last, UInt32(radius))
            XCTAssertTrue(root.usesWindowServerBlur)
            XCTAssertTrue(root.effect.isHidden) // No second, independently sampled material on top.
            XCTAssertEqual(root.effect.alphaValue, 1)
            XCTAssertEqual(root.titlebarBackground.backgroundOpacity, 0.216, accuracy: 0.001)
        }
        settings.set(enabled: true, percent: 60, blurPercent: 0)
        root.apply(settings)
        XCTAssertEqual(radii.last, 0); XCTAssertFalse(root.usesWindowServerBlur)
        XCTAssertTrue(root.effect.isHidden)
        settings.set(enabled: true, percent: 60, blurPercent: 90)
        root.apply(settings)
        let count = radii.count
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        XCTAssertEqual(radii.count, count + 1)
        root.stopBackdropBlur()
        XCTAssertEqual(radii.last, 0); XCTAssertNil(backend.windowID)
    }

    func testFallbackAlwaysUsesFullMaterialAlpha() throws {
        _ = NSApplication.shared
        let name = "Docklark.BlurFallbackTests.\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let root = WorkspaceBackgroundView(frame: NSRect(x: 0, y: 0, width: 400, height: 240),
            backdropBlur: WindowBackdropBlur(setter: nil))
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        defer { window.close() }
        let settings = WindowOpacitySettings(defaults: defaults, reduceTransparency: { false })
        for strength in [1, 50, 90, 100] {
            settings.set(enabled: true, percent: 60, blurEnabled: true, blurPercent: strength)
            root.apply(settings)
            XCTAssertFalse(root.usesWindowServerBlur)
            XCTAssertFalse(root.effect.isHidden)
            XCTAssertEqual(root.effect.alphaValue, 1)
        }
    }

    func testNativeBackendAcceptsAndClearsRadiusOnAnOwnedWindow() throws {
        _ = NSApplication.shared
        guard WindowBackdropBlur.isAvailable else { throw XCTSkip("WindowServer radius API unavailable; AppKit fallback applies") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false; window.backgroundColor = NSColor(calibratedWhite: 0, alpha: 0.001)
        let backend = WindowBackdropBlur()
        defer { backend.clear(); window.close() }
        for radius in [30, 60, 108, 120, 0] {
            XCTAssertTrue(backend.apply(windowNumber: window.windowNumber, radius: radius))
            XCTAssertEqual(backend.appliedRadius, UInt32(radius))
        }
    }
}
