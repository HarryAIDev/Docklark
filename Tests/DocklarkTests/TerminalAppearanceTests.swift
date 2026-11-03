import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import Docklark

@MainActor
final class TerminalAppearanceTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "DocklarkAppearanceTests-\(UUID())", value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }; return value
    }
    private func fixture() throws -> (CatalogStore, TerminalColorSettings, WindowOpacitySettings) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let colors = TerminalColorSettings(defaults: defaults()); colors.configure(store: store)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (store, colors, WindowOpacitySettings(defaults: defaults()))
    }
    private func workspace(_ fixture: (CatalogStore, TerminalColorSettings, WindowOpacitySettings)) -> SessionWindowController {
        let result = SessionWindowController(store: fixture.0, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), colors: fixture.1, opacity: fixture.2)
        result.showWindow(nil)
        addTeardownBlock { @MainActor in result.window?.close() }; return result
    }
    private func open(_ workspace: SessionWindowController, profile: ConnectionProfile? = nil) throws -> SSHSession {
        workspace.open(profile ?? ConnectionProfile(name: "测试连接", host: "example.invalid", username: "offline"), startImmediately: false)
        let session = try XCTUnwrap(workspace.selected)
        session.terminal.suspendsRenderingWhenNotVisible = false; return session
    }
    private func settle(_ window: NSWindow?) async throws {
        window?.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(220))
        window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        for terminal in descendants(view).compactMap({ $0 as? TerminalView }) { terminal.frameTick() }
        view.displayIfNeeded()
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width),
            pixelsHigh: Int(view.bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        view.cacheDisplay(in: view.bounds, to: image); return image
    }
    private func capture(_ window: NSWindow?, name: String) throws {
        guard let root = window?.contentView, let directory = UITestEvidence.directory else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try XCTUnwrap(try bitmap(root).representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
    }
    private func contains(_ rgb: UInt32, in bitmap: NSBitmapImageRep, atLeast count: Int = 10) -> Bool {
        let target = SearchColorSettings.color(rgb)
        var found = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(color.redComponent - target.redComponent) < 0.025 && abs(color.greenComponent - target.greenComponent) < 0.025 && abs(color.blueComponent - target.blueComponent) < 0.025 {
                    found += 1; if found >= count { return true }
                }
            }
        }
        return false
    }
    func testPaletteRendersANSIAndTrueColorAndPreservesBufferSelectionAndScroll() async throws {
        XCTAssertEqual(TerminalPalette.builtIns[0].ansi, Color.terminalAppColors.map {
            UInt32($0.red / 257) << 16 | UInt32($0.green / 257) << 8 | UInt32($0.blue / 257)
        })
        let fixture = try fixture(), workspace = workspace(fixture), session = try open(workspace)
        let terminal = session.terminal
        terminal.feed(text: PalettePreviewTerminal.sample + String(repeating: "\r\nline\u{1b}[31m red\u{1b}[0m", count: 120))
        try await settle(workspace.window)
        terminal.selectAll()
        let before = terminal.getBufferAsData(), selection = terminal.getSelection(), scroll = terminal.terminalStateSnapshot().viewportRow
        var palette = TerminalPalette.builtIns[0].copied(name: "渲染验证")
        palette.ansi[1] = 0xED4E91; palette.ansi[9] = 0x32CFAD
        palette.cursor = 0xF6A623; palette.cursorText = 0x001122
        palette.selectionBackground = 0x5B46C7; palette.selectionForeground = 0xF0F5FF
        XCTAssertTrue(fixture.1.save(palette)); fixture.1.apply(id: palette.id)
        try await settle(workspace.window)
        XCTAssertTrue(workspace.selected === session); XCTAssertEqual(terminal.getBufferAsData(), before)
        XCTAssertEqual(terminal.getSelection(), selection); XCTAssertEqual(terminal.terminalStateSnapshot().viewportRow, scroll)
        XCTAssertEqual(terminal.caretColor.rgbValue, palette.cursor); XCTAssertEqual(terminal.caretTextColor?.rgbValue, palette.cursorText)
        XCTAssertEqual(terminal.selectedTextBackgroundColor.rgbValue, palette.selectionBackground)
        XCTAssertEqual(terminal.selectedTextForegroundColor.rgbValue, palette.selectionForeground)
        terminal.withTerminal { engine in
            for index in 0..<16 {
                let color = engine.paletteColor(index: index)
                XCTAssertEqual(color?.red, UInt16((palette.ansi[index] >> 16) & 255) * 257)
                XCTAssertEqual(color?.green, UInt16((palette.ansi[index] >> 8) & 255) * 257)
                XCTAssertEqual(color?.blue, UInt16(palette.ansi[index] & 255) * 257)
            }
        }
        let second = try open(workspace)
        second.terminal.feed(text: "\u{1b}[31m████████ ANSI RED\u{1b}[91m████████ BRIGHT RED\u{1b}[0m\r\n\u{1b}[38;2;90;180;240m████████ TRUECOLOR\u{1b}[0m\r\n" + PalettePreviewTerminal.sample)
        try await settle(workspace.window)
        let rendered = try bitmap(second.terminal)
        XCTAssertTrue(contains(palette.ansi[1], in: rendered)); XCTAssertTrue(contains(palette.ansi[9], in: rendered))
        XCTAssertTrue(contains(0x5AB4F0, in: rendered))
        try capture(workspace.window, name: "appearance-custom-palette.png")
    }
    func testExplicitSchemeSurvivesInterfaceChangesAndPreservesRemoteOSCPalette() async throws {
        let fixture = try fixture(), workspace = workspace(fixture), session = try open(workspace)
        fixture.1.apply(id: "builtin.xterm")
        session.terminal.feed(text: "\u{1b}]4;1;#123456\u{7}")
        try await settle(workspace.window)
        workspace.window?.appearance = NSAppearance(named: .aqua); try await settle(workspace.window)
        workspace.window?.appearance = NSAppearance(named: .darkAqua); try await settle(workspace.window)
        session.terminal.withTerminal { engine in
            XCTAssertEqual(engine.paletteColor(index: 1)?.red, 0x1212)
            XCTAssertEqual(engine.paletteColor(index: 1)?.green, 0x3434)
            XCTAssertEqual(engine.paletteColor(index: 196)?.red, 0xFFFF)
            XCTAssertEqual(engine.paletteColor(index: 196)?.green, 0)
        }
        XCTAssertEqual(session.terminal.nativeBackgroundColor.rgbValue, 0)
        fixture.1.apply(.system)
        workspace.window?.appearance = NSAppearance(named: .aqua); try await settle(workspace.window)
        XCTAssertEqual(session.terminal.nativeBackgroundColor.rgbValue, 0xFFFFFF)
    }
    func testFullScreenColorSettingPersistsAndUpdatesExistingTerminalsWithoutReinstallingPalette() async throws {
        let preferences = defaults()
        let colors = TerminalColorSettings(defaults: preferences)
        let terminal = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        terminal.colorSettings = colors
        terminal.temporaryPaletteID = "builtin.soft-dark"
        let background = terminal.nativeBackgroundColor.rgbValue
        let center = ThemeCenterController(colors: colors, sessionProvider: { nil })
        let window = NSWindow(contentViewController: center)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let title = L10n.text("terminal_color_settings.light_full_screen")
        let button = try XCTUnwrap(descendants(center.view).compactMap { $0 as? NSButton }.first { $0.title == title })
        XCTAssertEqual(button.state, .off)
        terminal.feed(text: "\u{1b}]4;1;#123456\u{7}")
        button.performClick(nil)
        XCTAssertTrue(terminal.withTerminal { $0.prefersLightAlternateScreen })
        XCTAssertTrue(TerminalColorSettings(defaults: preferences).prefersLightFullScreenColors)
        XCTAssertEqual(terminal.nativeBackgroundColor.rgbValue, background)
        XCTAssertEqual(terminal.withTerminal { $0.paletteColor(index: 1)?.red }, 0x1212)
        if let directory = UITestEvidence.directory {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            window.title = L10n.text("common.terminal_color_scheme")
            window.makeKeyAndOrderFront(nil)
            try await settle(window)
            let screenshot = Process()
            screenshot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            screenshot.arguments = ["-x", "-o", "-l", String(window.windowNumber),
                URL(fileURLWithPath: directory).appendingPathComponent("vim-light-highlights-setting.png").path]
            try screenshot.run()
            screenshot.waitUntilExit()
            XCTAssertEqual(screenshot.terminationStatus, 0)
        }
        let menu = colors.makeMenu()
        let index = menu.indexOfItem(withTitle: title)
        guard index >= 0 else { return XCTFail("Missing full-screen color preference in the menu") }
        XCTAssertEqual(try XCTUnwrap(menu.item(at: index)).state, .on)
        menu.performActionForItem(at: index)
        XCTAssertEqual(button.state, .off)
        XCTAssertFalse(terminal.withTerminal { $0.prefersLightAlternateScreen })
    }

    func testDraftCancelSaveAndDeletionGuards() throws {
        let fixture = try fixture(), settings = fixture.1
        let controller = TerminalPaletteManagerController(settings: settings)
        defer { controller.cancelChanges(); controller.window?.close() }
        controller.createPalette(copySelected: true)
        let cancelledID = controller.draft.id
        controller.nameField.stringValue = "未保存修改"; controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertTrue(controller.hasUnsavedChanges); XCTAssertTrue(fixture.0.value.terminalPalettes.isEmpty)
        controller.cancelChanges(); XCTAssertFalse(controller.hasUnsavedChanges)
        XCTAssertFalse(settings.palettes.contains { $0.id == cancelledID })
        controller.createPalette(copySelected: true)
        controller.nameField.stringValue = "保存配色"; controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertTrue(controller.saveDraft())
        let id = controller.draft.id
        XCTAssertEqual(fixture.0.value.terminalPalettes.first?.name, "保存配色")
        settings.apply(id: id); XCTAssertFalse(settings.delete(id))
        settings.apply(.dark)
        let profile = ConnectionProfile(name: "引用方案", host: "example.invalid", username: "u", terminalPaletteID: id)
        XCTAssertTrue(fixture.0.upsert(profile)); XCTAssertFalse(settings.delete(id))
        XCTAssertTrue(fixture.0.modify { $0.connections.removeAll() })
        let workspace = workspace(fixture), session = try open(workspace, profile: profile)
        XCTAssertFalse(settings.delete(id))
        workspace.closeTab(session.id)
        XCTAssertTrue(settings.delete(id)); XCTAssertTrue(fixture.0.value.terminalPalettes.isEmpty)
    }
    func testFailedPaletteSavePreservesCatalogAndCurrentAppearance() throws {
        let fixture = try fixture(), palette = TerminalPalette.builtIns[0].copied(name: "原方案")
        fixture.0.reportError = { _, _ in }
        XCTAssertTrue(fixture.1.save(palette)); fixture.1.apply(id: palette.id)
        let before = fixture.0.value, url = fixture.0.file.url, data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url); try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        var next = palette; next.background = 0x112233
        XCTAssertFalse(fixture.1.save(next)); XCTAssertEqual(fixture.0.value, before)
        XCTAssertEqual(fixture.1.resolved(), palette)
        try FileManager.default.removeItem(at: url); try data.write(to: url)
        XCTAssertEqual(try fixture.0.file.load(), before)
    }
    func testGlobalPersistenceAndProfileOverridesUpdateAllWindows() throws {
        let fixture = try fixture(), one = workspace(fixture), two = workspace(fixture)
        var palette = TerminalPalette.builtIns[4].copied(name: "共享方案")
        XCTAssertTrue(fixture.1.save(palette))
        let profile = ConnectionProfile(name: "指定配色", host: "example.invalid", username: "u", terminalPaletteID: palette.id)
        XCTAssertTrue(fixture.0.upsert(profile))
        let a = try open(one, profile: profile), b = try open(two, profile: profile)
        fixture.1.apply(.light)
        XCTAssertEqual(a.terminal.appliedPalette, palette); XCTAssertEqual(b.terminal.appliedPalette, palette)
        palette.background = 0x112233; XCTAssertTrue(fixture.1.save(palette))
        XCTAssertEqual(a.terminal.nativeBackgroundColor.rgbValue, 0x112233); XCTAssertEqual(b.terminal.nativeBackgroundColor.rgbValue, 0x112233)
        let preferences = defaults(), persistent = TerminalColorSettings(defaults: preferences)
        preferences.set("light", forKey: "Docklark.TerminalColorScheme")
        XCTAssertEqual(TerminalColorSettings(defaults: preferences).selectedID, TerminalPalette.lightID)
        persistent.apply(id: "builtin.xterm")
        XCTAssertEqual(TerminalColorSettings(defaults: preferences).selectedID, "builtin.xterm")
    }
    func testTabOverridesRightClickDefaultsMovesAndCloseHitArea() async throws {
        let fixture = try fixture(), source = workspace(fixture), target = workspace(fixture)
        var profile = ConnectionProfile(name: "很长的生产环境服务器标签用于验证省略和完整提示", host: "example.invalid", username: "u", tabColorRGB: 0x64B5F6)
        XCTAssertTrue(fixture.0.upsert(profile))
        let first = try open(source, profile: profile), second = try open(source, profile: profile), third = try open(target, profile: profile)
        source.setTabColor(0xE57373, for: first.id)
        profile.tabColorRGB = 0x81C784; XCTAssertTrue(fixture.0.upsert(profile))
        XCTAssertEqual(first.tabAppearance.color, 0xE57373); XCTAssertEqual(second.tabAppearance.color, 0x81C784)
        XCTAssertEqual(third.tabAppearance.color, 0x81C784)
        let pane = try XCTUnwrap(source.panes[source.layout.activePane])
        let unselected = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == first.id })
        let menu = unselected.makeColorMenu(), selected = source.selectedTabID
        let item = try XCTUnwrap(menu.item(withTitle: L10n.text("session_tab_button.purple")))
        XCTAssertTrue(NSApp.sendAction(item.action!, to: item.target, from: item))
        XCTAssertEqual(source.selectedTabID, selected); XCTAssertEqual(first.tabAppearance.colorOverride, 0xBA68C8)
        XCTAssertTrue(source.saveTabColorAsDefault(first.id)); XCTAssertNil(first.tabAppearance.colorOverride)
        XCTAssertEqual(second.tabAppearance.color, 0xBA68C8); XCTAssertEqual(third.tabAppearance.color, 0xBA68C8)
        source.setTabColor(0xFFB74D, for: first.id)
        try await settle(source.window)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(first.id, from: source, to: target, pane: target.layout.activePane))
        XCTAssertTrue(target.session(first.id) === first); XCTAssertEqual(first.tabAppearance.color, 0xFFB74D)
        try await settle(target.window)
        let targetPane = try XCTUnwrap(target.panes[target.layout.activePane])
        let button = try XCTUnwrap(targetPane.tabButtons.first { $0.sessionID == first.id })
        XCTAssertEqual(button.fillColor.rgbValue, 0xFFB74D)
        XCTAssertLessThanOrEqual(button.bounds.width, 260); XCTAssertTrue(button.toolTip?.contains(profile.name) == true)
        XCTAssertTrue(button.closeButton.superview === button)
        let hit = targetPane.tabBar.row.hitTest(button.convert(NSPoint(x: button.bounds.maxX - 14, y: button.bounds.midY), to: targetPane.tabBar.row.superview))
        XCTAssertTrue(hit === button.closeButton)
        // XCTest can run while inactive; make the screen-space hit-test target explicit.
        target.window?.orderFront(nil)
        let screenPoint = target.window!.convertPoint(toScreen: button.convert(NSPoint(x: 2, y: button.bounds.midY), to: nil))
        let destination = try XCTUnwrap(SessionMoveCoordinator.shared.destination(at: screenPoint))
        XCTAssertEqual(destination.pane.id, targetPane.id)
        XCTAssertEqual(destination.index, targetPane.state?.tabs.firstIndex(of: first.id))
        XCTAssertTrue(SessionMoveCoordinator.shared.move(first.id, from: target, to: target, pane: targetPane.id, index: 0))
        XCTAssertEqual(targetPane.state?.tabs.first, first.id); XCTAssertEqual(first.tabAppearance.color, 0xFFB74D)
        target.select(third.id)
        let close = try XCTUnwrap(targetPane.tabButtons.first { $0.sessionID == first.id }?.closeButton)
        close.performClick(nil)
        XCTAssertNil(target.session(first.id)); XCTAssertEqual(target.selectedTabID, third.id)
    }
    func testTabDefaultBackgroundAndSplitColorSurviveThemeChanges() async throws {
        let fixture = try fixture(), workspace = workspace(fixture)
        let a = try open(workspace), b = try open(workspace)
        workspace.setTabColor(0x64B5F6, for: b.id)
        workspace.window?.setContentSize(NSSize(width: 1280, height: 820)); try await settle(workspace.window)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: workspace, to: workspace, pane: workspace.layout.activePane, edge: .right))
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            workspace.window?.appearance = NSAppearance(named: appearance); try await settle(workspace.window)
            for pane in workspace.panes.values {
                let button = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == pane.state?.selected })
                XCTAssertEqual(button.fillColor.rgbValue, button.sessionID == a.id ? 0xD9D9D9 : 0x64B5F6)
                pane.selected?.terminal.feed(text: PalettePreviewTerminal.sample)
            }
            try await settle(workspace.window); try capture(workspace.window, name: "appearance-tabs-\(name).png")
        }
    }
    func testTemporaryHomeColorCarriesIntoConnectionAndCannotBeSaved() throws {
        let fixture = try fixture(), workspace = workspace(fixture), home = try XCTUnwrap(workspace.selectedTabID)
        workspace.setTabColor(0x4DD0E1, for: home); XCTAssertFalse(workspace.saveTabColorAsDefault(home))
        let session = try open(workspace)
        XCTAssertEqual(session.tabAppearance.colorOverride, 0x4DD0E1)
        XCTAssertFalse(workspace.saveTabColorAsDefault(session.id))
        workspace.setTabColor(nil, for: session.id); XCTAssertNil(session.tabAppearance.color)
    }
    func testOverflowLeavesFullHeightForTabsAndBothAccessibleActions() async throws {
        let fixture = try fixture(), workspace = workspace(fixture)
        for index in 0..<12 { _ = try open(workspace, profile: ConnectionProfile(name: "服务器 \(index)", host: "example.invalid", username: "u")) }
        try await settle(workspace.window)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        XCTAssertGreaterThan(pane.tabBar.row.bounds.width, pane.tabBar.contentView.bounds.width)
        // AppKit may request legacy scrolling after an input-device change.
        // The tab bar must keep its content height through that transition.
        pane.tabBar.scrollerStyle = .legacy
        try await settle(workspace.window)
        XCTAssertEqual(pane.tabBar.scrollerStyle, .overlay)
        for tab in pane.tabButtons {
            XCTAssertEqual(tab.bounds.height, 28, accuracy: 0.1)
            XCTAssertGreaterThanOrEqual(pane.tabBar.contentView.bounds.height, tab.bounds.height)
            let buttons = tab.subviews.compactMap { $0 as? NSButton }
            XCTAssertEqual(buttons.count, 2)
            // AppKit exposes buttons through accessibility cell proxies. The
            // native AX acceptance also checks that both actions are present.
            XCTAssertTrue(buttons.allSatisfy { $0.accessibilityLabel()?.isEmpty == false && $0.action != nil && $0.target != nil })
        }
        let moving = try XCTUnwrap(workspace.selectedTabID)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(moving, from: workspace, to: workspace, pane: pane.id, edge: .right))
        try await settle(workspace.window)
        for splitPane in workspace.panes.values {
            XCTAssertEqual(splitPane.tabBar.scrollerStyle, .overlay)
            XCTAssertGreaterThanOrEqual(splitPane.tabBar.contentView.bounds.height, 28)
        }
    }
    func testOpacityLiveClampingPersistenceAndOnlyWorkspaceWindows() throws {
        let fixture = try fixture(), preferences = defaults()
        preferences.set(true, forKey: "Docklark.WindowTransparencyEnabled")
        preferences.set(67, forKey: "Docklark.WindowOpacityPercent")
        preferences.set(false, forKey: "Docklark.WindowBlurEnabled")
        let settings = WindowOpacitySettings(defaults: preferences, reduceTransparency: { false })
        let one = SessionWindowController(store: fixture.0, allowsConnections: false, colors: fixture.1, opacity: settings)
        defer { one.window?.close() }
        let panel = WindowOpacityController(settings: settings)
        defer { panel.window?.close() }
        XCTAssertEqual(one.window?.alphaValue, 1)
        let first = try open(one)
        XCTAssertEqual(first.terminal.backgroundOpacity, 0.67, accuracy: 0.001)
        XCTAssertFalse(settings.blurEnabled)
        settings.set(enabled: true, percent: 67)
        XCTAssertEqual(one.window!.alphaValue, 1)
        XCTAssertEqual(panel.window?.alphaValue, 1)
        let two = SessionWindowController(store: fixture.0, allowsConnections: false, colors: fixture.1, opacity: settings)
        defer { two.window?.close() }
        let second = try open(two)
        XCTAssertEqual(two.window!.alphaValue, 1)
        XCTAssertEqual(second.terminal.backgroundOpacity, 0.67, accuracy: 0.001)
        XCTAssertEqual(WindowOpacitySettings(defaults: preferences).percent, 67)
        XCTAssertTrue(WindowOpacitySettings(defaults: preferences).enabled)
        settings.set(enabled: false, percent: 67); XCTAssertEqual(one.window?.alphaValue, 1); XCTAssertEqual(two.window?.alphaValue, 1)
        XCTAssertEqual(first.terminal.backgroundOpacity, 1)
        settings.set(enabled: true, percent: -10); XCTAssertEqual(first.terminal.backgroundOpacity, 0, accuracy: 0.001)
        settings.set(enabled: true, percent: 200); XCTAssertEqual(settings.percent, 100)
        settings.set(enabled: true, percent: 60, blurEnabled: true)
        XCTAssertTrue(WindowOpacitySettings(defaults: preferences).blurEnabled)
        XCTAssertEqual(panel.blur.state, .on)
        settings.restoreDefaults(); XCTAssertTrue(settings.enabled); XCTAssertEqual(two.window?.alphaValue, 1)
        XCTAssertTrue(settings.blurEnabled); XCTAssertEqual(second.terminal.backgroundOpacity, 0.729, accuracy: 0.001)
        XCTAssertEqual(settings.percent, 90); XCTAssertEqual(settings.blurPercent, 50)
        XCTAssertTrue(panel.blur.isEnabled)
    }
    func testEditorsFitAndPalettePreviewChangesWithoutApplying() async throws {
        let fixture = try fixture(), manager = TerminalPaletteManagerController(settings: fixture.1)
        manager.showWindow(nil); defer { manager.cancelChanges(); manager.window?.close() }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            manager.window?.appearance = NSAppearance(named: appearance); try await settle(manager.window)
            let root = try XCTUnwrap(manager.window?.contentView)
            for view in descendants(root).filter({ $0 is ColorValueEditor || $0 is NSButton || $0 === manager.nameField }) {
                XCTAssertTrue(root.bounds.contains(view.convert(view.bounds, to: root)), "Out of bounds: \(view)")
                XCTAssertFalse(view.hasAmbiguousLayout, "Ambiguous layout: \(view)")
            }
            try capture(manager.window, name: "appearance-palette-manager-\(name).png")
        }
        manager.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertEqual(manager.preview.nativeBackgroundColor.rgbValue, 0xFFFFFF)
        XCTAssertEqual(fixture.1.selectedID, TerminalPalette.darkID)
        let profile = ConnectionProfile(name: "彩色连接", host: "example.invalid", username: "u", terminalPaletteID: "builtin.xterm", tabColorRGB: 0x64B5F6)
        let editor = makeConnectionEditor(existing: profile, colors: fixture.1)
        editor.showWindow(nil); defer { editor.window?.close() }
        try await settle(editor.window)
        XCTAssertEqual(editor.tabColorPicker.value, 0x64B5F6)
        XCTAssertEqual(editor.terminalColorPicker.selectedItem?.representedObject as? String, "builtin.xterm")
        try capture(editor.window, name: "appearance-connection-editor.png")
    }
}
