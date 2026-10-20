import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import XShellMac

@MainActor
final class WorkspaceBackgroundTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "Docklark.BackgroundTests.\(UUID())", value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        return value
    }
    private func workspace(_ settings: WindowOpacitySettings) -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let colors = TerminalColorSettings(defaults: defaults()); colors.configure(store: store)
        let result = SessionWindowController(store: store, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), colors: colors, opacity: settings)
        result.showWindow(nil)
        addTeardownBlock { @MainActor in
            result.window?.close()
            try? FileManager.default.removeItem(at: directory)
        }
        return result
    }
    private func open(_ workspace: SessionWindowController) throws -> SSHSession {
        workspace.open(ConnectionProfile(name: "背景测试", host: "example.invalid", username: "offline"), startImmediately: false)
        return try XCTUnwrap(workspace.selected)
    }
    private func settle(_ window: NSWindow?) async throws {
        window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    func testDefaultPresetPreservesSavedDisabledAndZeroValuesAndRestoresPanel() {
        _ = NSApplication.shared
        let preferences = defaults()
        let initial = WindowOpacitySettings(defaults: preferences, reduceTransparency: { false })
        XCTAssertTrue(initial.enabled); XCTAssertTrue(initial.blurEnabled)
        XCTAssertEqual(initial.percent, 90); XCTAssertEqual(initial.blurPercent, 50)

        preferences.set(false, forKey: "Docklark.WindowTransparencyEnabled")
        preferences.set(false, forKey: "Docklark.WindowBlurEnabled")
        preferences.set(0, forKey: "Docklark.WindowOpacityPercent")
        preferences.set(0, forKey: "Docklark.WindowBlurPercent")
        let saved = WindowOpacitySettings(defaults: preferences, reduceTransparency: { false })
        XCTAssertFalse(saved.enabled); XCTAssertFalse(saved.blurEnabled)
        XCTAssertEqual(saved.percent, 0); XCTAssertEqual(saved.blurPercent, 0)

        let panel = WindowOpacityController(settings: saved)
        defer { panel.window?.close() }
        saved.restoreDefaults()
        XCTAssertEqual(panel.enabled.state, .on); XCTAssertEqual(panel.blur.state, .on)
        XCTAssertEqual(panel.slider.integerValue, 90); XCTAssertEqual(panel.blurSlider.integerValue, 50)
        XCTAssertEqual(panel.percent.stringValue, "90%"); XCTAssertEqual(panel.blurPercent.stringValue, "50%")
        let restored = WindowOpacitySettings(defaults: preferences, reduceTransparency: { false })
        XCTAssertTrue(restored.enabled); XCTAssertTrue(restored.blurEnabled)
        XCTAssertEqual(restored.percent, 90); XCTAssertEqual(restored.blurPercent, 50)
    }

    func testBlurBackgroundSurfacesAndTitlebarKeepContentOpaqueAndLaidOut() async throws {
        let settings = WindowOpacitySettings(defaults: defaults(), reduceTransparency: { false })
        settings.set(enabled: true, percent: 60, blurEnabled: true, blurPercent: 100)
        let workspace = workspace(settings), window = try XCTUnwrap(workspace.window)
        let root = try XCTUnwrap(window.contentView as? WorkspaceBackgroundView)
        let homePane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        XCTAssertEqual(try XCTUnwrap(homePane.terminalContainer.layer?.backgroundColor?.alpha), 0.216, accuracy: 0.001)
        let session = try open(workspace)
        try await settle(window)
        XCTAssertTrue(root.usesWindowServerBlur || !root.effect.isHidden)
        XCTAssertEqual(root.requestedBlurRadius, 120)
        XCTAssertEqual(root.effect.blendingMode, .behindWindow)
        XCTAssertEqual(root.effect.material, .underWindowBackground)
        XCTAssertEqual(root.effect.alphaValue, 1)
        XCTAssertEqual(root.titlebarBackground.backgroundOpacity, 0.216, accuracy: 0.001)
        XCTAssertGreaterThan(root.titlebarBackground.frame.height, 0)
        XCTAssertEqual(window.alphaValue, 1); XCTAssertFalse(window.isOpaque)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(session.terminal.alphaValue, 1)
        XCTAssertEqual(session.terminal.nativeForegroundColor.alphaComponent, 1)
        XCTAssertEqual(session.terminal.caretColor.alphaComponent, 1)
        XCTAssertEqual(session.terminal.selectedTextBackgroundColor.alphaComponent, 1)
        XCTAssertEqual(session.terminal.backgroundOpacity, 0.216, accuracy: 0.001)
        XCTAssertEqual(session.view.layer?.backgroundColor?.alpha, 0)
        XCTAssertEqual(homePane.terminalContainer.layer?.backgroundColor?.alpha, 0)
        XCTAssertEqual(homePane.tabStrip.backgroundOpacity, 0.216, accuracy: 0.001)
        XCTAssertEqual(workspace.commandController.view.backgroundOpacity, 0.216, accuracy: 0.001)
        let toolbar = workspace.commandToolbarHost.convert(workspace.commandToolbarHost.bounds, to: root)
        XCTAssertLessThanOrEqual(toolbar.maxY, window.contentLayoutRect.maxY + 0.5)
        settings.set(enabled: true, percent: 60, blurEnabled: false)
        XCTAssertTrue(root.effect.isHidden); XCTAssertEqual(session.terminal.backgroundOpacity, 0.6)
        settings.set(enabled: true, percent: 100, blurEnabled: true)
        XCTAssertTrue(root.effect.isHidden); XCTAssertEqual(session.terminal.backgroundOpacity, 1)
        settings.restoreDefaults()
        XCTAssertFalse(window.isOpaque); XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(session.terminal.backgroundOpacity, 0.729, accuracy: 0.001)
        XCTAssertEqual(root.requestedBlurRadius, 60)
    }

    func testBackgroundChangesPreserveRemoteColorsBufferAndSelectionAcrossThemesAndReset() async throws {
        let settings = WindowOpacitySettings(defaults: defaults(), reduceTransparency: { false })
        let workspace = workspace(settings), session = try open(workspace), terminal = session.terminal
        terminal.feed(text: "background test\r\n\u{1b}]11;#234567\u{7}\u{1b}]4;1;#123456\u{7}")
        try await settle(workspace.window)
        terminal.selectAll()
        let buffer = terminal.getBufferAsData(), selection = terminal.getSelection()
        terminal.withTerminal { XCTAssertEqual($0.paletteColor(index: 1)?.red, 0x1212) }
        for alpha in [0.2, 0.6, 0.95] {
            settings.set(enabled: true, percent: Int(alpha * 100), blurEnabled: true)
            XCTAssertEqual(terminal.getBufferAsData(), buffer)
            XCTAssertEqual(terminal.getSelection(), selection)
            XCTAssertEqual(terminal.nativeBackgroundColor.rgbValue, 0x234567)
            terminal.withTerminal { XCTAssertEqual($0.paletteColor(index: 1)?.red, 0x1212) }
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            workspace.window?.appearance = NSAppearance(named: appearance)
            try await settle(workspace.window)
            XCTAssertEqual(terminal.backgroundOpacity, 0.857375, accuracy: 0.001)
            XCTAssertEqual(terminal.nativeBackgroundColor.rgbValue, 0x234567)
        }
        workspace.colorSettings.apply(.light)
        XCTAssertEqual(terminal.nativeBackgroundColor.rgbValue, 0xFFFFFF)
        XCTAssertEqual(terminal.backgroundOpacity, 0.857375, accuracy: 0.001)
        terminal.resetConnectionState()
        XCTAssertEqual(terminal.backgroundOpacity, 0.857375, accuracy: 0.001)
        terminal.feed(text: "\u{1b}]11;#345678\u{7}")
        try await settle(workspace.window)
        XCTAssertEqual(terminal.nativeBackgroundColor.rgbValue, 0x345678)
        XCTAssertEqual(terminal.backgroundOpacity, 0.857375, accuracy: 0.001)
    }

    func testSplitAndMovedSessionsAdoptDestinationBackgroundSettings() async throws {
        let settings = WindowOpacitySettings(defaults: defaults(), reduceTransparency: { false })
        settings.set(enabled: true, percent: 55, blurEnabled: true)
        let source = workspace(settings), first = try open(source), second = try open(source)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(second.id, from: source, to: source,
            pane: source.layout.activePane, edge: .right))
        try await settle(source.window)
        XCTAssertEqual(source.panes.count, 2)
        for pane in source.panes.values {
            XCTAssertEqual(try XCTUnwrap(pane.selected?.terminal.backgroundOpacity), 0.166375, accuracy: 0.001)
            XCTAssertEqual(pane.terminalContainer.layer?.backgroundColor?.alpha, 0)
        }
        let other = WindowOpacitySettings(defaults: defaults(), reduceTransparency: { false })
        other.set(enabled: true, percent: 80, blurEnabled: false)
        let target = workspace(other)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(second.id, from: source, to: target, pane: target.layout.activePane))
        XCTAssertTrue(target.session(second.id) === second)
        XCTAssertEqual(second.terminal.backgroundOpacity, 0.8)
        settings.set(enabled: true, percent: 30)
        XCTAssertEqual(first.terminal.backgroundOpacity, 0.027, accuracy: 0.001)
        XCTAssertEqual(second.terminal.backgroundOpacity, 0.8)
    }

    func testReduceTransparencyOverridesAllWindowsWithoutChangingPreferences() throws {
        var reduce = false
        let settings = WindowOpacitySettings(defaults: defaults(), reduceTransparency: { reduce })
        settings.set(enabled: true, percent: 40, blurEnabled: true)
        let one = workspace(settings), two = workspace(settings)
        let first = try open(one), second = try open(two)
        reduce = true; settings.accessibilityChanged()
        for workspace in [one, two] {
            XCTAssertEqual(workspace.window?.alphaValue, 1)
            XCTAssertEqual(workspace.window?.isOpaque, true)
            XCTAssertEqual((workspace.window?.contentView as? WorkspaceBackgroundView)?.effect.isHidden, true)
        }
        XCTAssertEqual(first.terminal.backgroundOpacity, 1)
        XCTAssertEqual(second.terminal.backgroundOpacity, 1)
        XCTAssertTrue(settings.enabled); XCTAssertTrue(settings.blurEnabled); XCTAssertEqual(settings.percent, 40)
        reduce = false; settings.accessibilityChanged()
        XCTAssertEqual(first.terminal.backgroundOpacity, 0.064, accuracy: 0.001)
        XCTAssertEqual(second.terminal.backgroundOpacity, 0.064, accuracy: 0.001)
        let root = try XCTUnwrap(one.window?.contentView as? WorkspaceBackgroundView)
        XCTAssertTrue(root.usesWindowServerBlur || !root.effect.isHidden)
    }

    func testGlassRevealsMoreBackdropThroughoutTheSliderRange() {
        let settings = WindowOpacitySettings(defaults: defaults(), reduceTransparency: { false })
        var previous: CGFloat = -1
        for (percent, tint) in [(0, 0.0), (20, 0.008), (50, 0.125), (70, 0.343), (85, 0.614125), (100, 1.0)] {
            settings.set(enabled: true, percent: percent, blurEnabled: true)
            XCTAssertEqual(settings.backgroundOpacity, tint, accuracy: 0.00001)
            XCTAssertGreaterThan(settings.backgroundOpacity, previous)
            previous = settings.backgroundOpacity
            if percent > 0 && percent < 100 {
                XCTAssertLessThan(settings.backgroundOpacity, CGFloat(percent) / 100)
            }
            settings.set(enabled: true, percent: percent, blurEnabled: false)
            XCTAssertEqual(settings.backgroundOpacity, CGFloat(percent) / 100, accuracy: 0.00001)
        }
    }

    func testBlurSliderControlsOnlyEffectStrengthAndPersistsAcrossWindows() throws {
        let preferences = defaults()
        preferences.set(true, forKey: "Docklark.WindowBlurEnabled")
        let settings = WindowOpacitySettings(defaults: preferences, reduceTransparency: { false })
        XCTAssertEqual(settings.blurPercent, 50)
        settings.set(enabled: true, percent: 60)
        let one = workspace(settings), session = try open(one)
        let panel = WindowOpacityController(settings: settings)
        defer { panel.window?.close() }
        XCTAssertTrue(panel.blurSlider.isContinuous); XCTAssertTrue(panel.blurSlider.isEnabled)
        panel.blurSlider.integerValue = 35
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(panel.blurSlider.action), to: panel.blurSlider.target, from: panel.blurSlider))
        XCTAssertEqual(settings.blurPercent, 35)
        XCTAssertEqual(panel.blurPercent.stringValue, "35%")
        XCTAssertEqual(WindowOpacitySettings(defaults: preferences).blurPercent, 35)
        let two = workspace(settings)
        for window in [one.window, two.window] {
            let root = try XCTUnwrap(window?.contentView as? WorkspaceBackgroundView)
            XCTAssertEqual(root.effect.alphaValue, 1)
            XCTAssertEqual(root.requestedBlurRadius, 42)
            XCTAssertTrue(root.usesWindowServerBlur || !root.effect.isHidden)
            XCTAssertEqual(window?.alphaValue, 1)
        }
        // Strength changes must not darken the text or change the separate tint.
        XCTAssertEqual(session.terminal.alphaValue, 1)
        XCTAssertEqual(session.terminal.backgroundOpacity, 0.216, accuracy: 0.001)
        settings.set(enabled: true, percent: 60, blurPercent: -10)
        XCTAssertEqual(settings.blurPercent, 0)
        XCTAssertEqual(session.terminal.backgroundOpacity, 0.216, accuracy: 0.001)
        XCTAssertTrue((one.window?.contentView as? WorkspaceBackgroundView)?.effect.isHidden == true)
        XCTAssertEqual((one.window?.contentView as? WorkspaceBackgroundView)?.requestedBlurRadius, 0)
        settings.set(enabled: true, percent: 0, blurPercent: 200)
        XCTAssertEqual(settings.blurPercent, 100); XCTAssertEqual(session.terminal.backgroundOpacity, 0)
        XCTAssertEqual((two.window?.contentView as? WorkspaceBackgroundView)?.effect.alphaValue, 1)
        settings.set(enabled: true, percent: 0, blurEnabled: false)
        XCTAssertFalse(panel.blurSlider.isEnabled); XCTAssertEqual(settings.blurPercent, 100)
        settings.restoreDefaults()
        XCTAssertEqual(panel.blurSlider.isEnabled, WindowBackdropBlur.isAvailable)
        XCTAssertEqual(settings.blurPercent, 50); XCTAssertEqual(settings.percent, 90)
    }
}
