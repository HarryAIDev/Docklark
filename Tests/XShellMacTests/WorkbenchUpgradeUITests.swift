import AppKit
import SessionCore
import XCTest

@testable import XShellMac

@MainActor
final class WorkbenchUpgradeUITests: XCTestCase {
    private func fixture() throws -> (URL, CatalogStore, SessionWindowController) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: root.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false)
        workspace.open(.init(name: "Fixture", host: "example.test", username: "ops"), startImmediately: false)
        return (root, store, workspace)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func testViewsShareSessionMonitorWithoutOpeningConnections() throws {
        let (root, _, workspace) = try fixture()
        defer {
            workspace.window?.close()
            try? FileManager.default.removeItem(at: root)
        }
        let session = try XCTUnwrap(workspace.selected)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        let shared = SessionMonitoringService.shared.monitor(for: session)
        XCTAssertTrue(pane.resourceMonitor === shared)
        SessionMonitoringService.shared.register(session)
        XCTAssertTrue(SessionMonitoringService.shared.monitor(for: session) === shared)
        XCTAssertFalse(shared.isCollecting)
    }
    func testTemporaryThemeSurvivesGlobalChangeAndRestoresInheritance() throws {
        let terminal = DocklarkTerminalView(frame: .zero)
        let domain = "Docklark.ThemeTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let colors = TerminalColorSettings(defaults: defaults)
        terminal.colorSettings = colors
        terminal.configureColors(id: TerminalPalette.darkID, legacy: nil)
        terminal.temporaryPaletteID = "builtin.nord"
        colors.apply(id: TerminalPalette.lightID)
        XCTAssertEqual(terminal.appliedPalette?.id, "builtin.nord")
        terminal.temporaryPaletteID = nil
        XCTAssertEqual(terminal.appliedPalette?.id, TerminalPalette.darkID)
    }
    func testToolCenterReusesCatalogContentAcrossPageSwitches() throws {
        let (root, store, workspace) = try fixture()
        defer {
            workspace.window?.close()
            try? FileManager.default.removeItem(at: root)
        }
        let tools = ToolCenterController(store: store)
        tools.preferredWorkspace = workspace
        defer { tools.window?.close() }
        tools.show(.connections)
        tools.window?.contentView?.layoutSubtreeIfNeeded()
        let first = descendants(try XCTUnwrap(tools.window?.contentView)).compactMap { $0 as? NSTableView }.first {
            $0.identifier?.rawValue == "Docklark.CatalogEntries"
        }
        XCTAssertNotNil(first)
        tools.selectPage(.overview)
        tools.window?.contentView?.layoutSubtreeIfNeeded()
        let overview = descendants(try XCTUnwrap(tools.window?.contentView)).compactMap { $0 as? NSTableView }.first {
            $0.identifier?.rawValue == "Docklark.Tools.Table"
        }
        XCTAssertGreaterThan(try XCTUnwrap(overview?.enclosingScrollView).bounds.width, 850)
        tools.selectPage(.overview)
        tools.selectPage(.connections)
        let second = descendants(try XCTUnwrap(tools.window?.contentView)).compactMap { $0 as? NSTableView }.first {
            $0.identifier?.rawValue == "Docklark.CatalogEntries"
        }
        XCTAssertTrue(first === second)
    }
    func testInspectorCanOpenAndCloseWithoutRemovingTerminal() async throws {
        let (root, _, workspace) = try fixture()
        defer {
            workspace.window?.close()
            try? FileManager.default.removeItem(at: root)
        }
        workspace.showWindow(nil)
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        workspace.toolPanels.toggleInspector()
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNotNil(workspace.selected?.terminal.window)
        workspace.toolPanels.toggleInspector()
        XCTAssertNotNil(workspace.selected?.terminal.window)
    }
    func testInspectorDividerCapturesInputAndResizesWithinBounds() async throws {
        let (root, _, workspace) = try fixture()
        defer {
            workspace.window?.close()
            try? FileManager.default.removeItem(at: root)
        }
        workspace.showWindow(nil)
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        workspace.toolPanels.toggleInspector()
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let handle = try XCTUnwrap(descendants(workspace.toolPanels.view).compactMap { $0 as? SplitDividerHandle }.first)
        let split = try XCTUnwrap(handle.superview as? NSSplitView)
        let point = split.convert(NSPoint(x: handle.frame.midX, y: handle.frame.midY), to: split.superview)
        XCTAssertTrue(split.hitTest(point) === handle)
        let before = split.arrangedSubviews[0].frame.width
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: try XCTUnwrap(workspace.window).windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 123))
        handle.keyDown(with: key)
        try await Task.sleep(for: .milliseconds(60))
        split.layoutSubtreeIfNeeded()
        XCTAssertLessThan(split.arrangedSubviews[0].frame.width, before - 5)
        XCTAssertGreaterThanOrEqual(split.arrangedSubviews[1].frame.width, 280)
        XCTAssertLessThanOrEqual(split.arrangedSubviews[1].frame.width, 480)
        workspace.toolPanels.toggleInspector()
        XCTAssertFalse(descendants(workspace.toolPanels.view).contains { $0 is SplitDividerHandle })
    }
    func testGlobalTypographyPersistsAndPreservesSessionOverrides() throws {
        let domain = "Docklark.TypographyTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = TerminalTypographySettings(defaults: defaults)
        let inherited = DocklarkTerminalView(frame: .zero)
        let custom = DocklarkTerminalView(frame: .zero)
        settings.register(inherited)
        settings.register(custom)
        custom.font = .monospacedSystemFont(ofSize: 22, weight: .regular)
        let font = NSFont.monospacedSystemFont(ofSize: 17, weight: .regular)
        XCTAssertTrue(settings.apply(font, selected: inherited))
        XCTAssertEqual(inherited.font.pointSize, 17)
        XCTAssertEqual(custom.font.pointSize, 22)
        XCTAssertEqual(TerminalTypographySettings(defaults: defaults).font.pointSize, 17)
    }
    func testCalibratedThemeColorsAreConvertedToSRGB() throws {
        let rgb = try ImportedPaletteColorSpace.convert("Calibrated", 35.0 / 255, 39.0 / 255, 49.0 / 255)
        XCTAssertEqual(Int((rgb.0 * 255).rounded()), 47)
        XCTAssertEqual(Int((rgb.1 * 255).rounded()), 52)
        XCTAssertEqual(Int((rgb.2 * 255).rounded()), 64)
        XCTAssertThrowsError(try ImportedPaletteColorSpace.convert("Unknown", 0, 0, 0))
    }
    private final class Session: SFTPBrowserSession {
        let id = UUID(), inputGeneration = UUID()
        let canOpenSFTP = true
        let endpointLabel = "ops@example.test:22"
        let sftpEndpoint: SFTPEndpoint? = nil
        let auxiliaryUnavailableReason: String? = "offline"
    }
    func testSFTPReparentingKeepsControllerAndGeneration() async throws {
        _ = NSApplication.shared
        let session = Session()
        let controller = SFTPBrowserWindowController(session: session)
        let originalFrame = try XCTUnwrap(controller.window?.frame)
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 400), styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        defer {
            controller.restoreWindow()
            controller.window?.close()
            hostWindow.close()
        }
        var detached = false
        controller.embed(in: try XCTUnwrap(hostWindow.contentView), onDetach: { detached = true })
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(controller.isEmbedded)
        XCTAssertEqual(controller.generation, session.inputGeneration)
        XCTAssertFalse(hostWindow.contentView!.subviews.isEmpty)
        controller.restoreWindow()
        XCTAssertTrue(detached)
        XCTAssertFalse(controller.isEmbedded)
        XCTAssertNotNil(controller.window?.contentViewController)
        XCTAssertEqual(controller.window?.frame, originalFrame)
        XCTAssertTrue(controller.isAvailable)
    }
}
