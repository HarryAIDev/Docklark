import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class WorkspaceHoverDetailTests: XCTestCase {
    private func fixture() throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = "Docklark.HoverDetails." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            colors: TerminalColorSettings(defaults: defaults), opacity: WindowOpacitySettings(defaults: defaults),
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        workspace.showWindow(nil)
        addTeardownBlock { @MainActor in
            HoverTooltipController.shared.dismiss(); workspace.window?.close()
            defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: directory)
        }
        return workspace
    }
    private func settle(_ workspace: SessionWindowController) async throws {
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func point(at view: NSView) -> NSPoint { view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil) }
    private func capture(_ workspace: SessionWindowController, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let window = workspace.window else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        window.contentView?.displayIfNeeded()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory + "/" + name + ".png"]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }

    func testAddButtonKeepsSizeHasThreePointGapAndPreservesTabAndSplitActions() async throws {
        let workspace = try fixture()
        for _ in 0..<11 { workspace.addHomeTab() }
        workspace.window?.setContentSize(NSSize(width: 850, height: 650)); try await settle(workspace)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        pane.tabBar.scrollHorizontally(by: 10000); try await settle(workspace)
        let add = try XCTUnwrap(descendants(pane.tabBar).compactMap { $0 as? ActionButton }.first { $0.identifier?.rawValue == "Docklark.AddTab" })
        let host = try XCTUnwrap(add.superview)
        let original = ActionButton("＋") {}
        XCTAssertEqual(add.bounds.width, original.fittingSize.width, accuracy: 0.1)
        XCTAssertEqual(add.bounds.height, original.fittingSize.height, accuracy: 0.1)
        XCTAssertEqual(add.alignmentRect(forFrame: add.frame).minY - host.bounds.minY, 3, accuracy: 0.1)
        XCTAssertTrue(add.hoverFeedback.enabled); XCTAssertFalse(add.accessibilityLabel()?.isEmpty ?? true)
        XCTAssertEqual(pane.tabBar.bounds.height, 30, accuracy: 0.1)
        XCTAssertTrue(pane.tabButtons.allSatisfy { abs($0.bounds.height - 28) < 0.1 })
        let point = point(at: add), responder = workspace.window?.firstResponder
        pane.tabBar.hoverLocation = { _ in point }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            workspace.window?.appearance = NSAppearance(named: appearance); pane.tabBar.reconcileButtonHover()
            XCTAssertTrue(add.hoverFeedback.isHovered)
            XCTAssertEqual(add.layer?.backgroundColor?.alpha ?? 0, 0.13, accuracy: 0.001)
            XCTAssertTrue(workspace.window?.firstResponder === responder)
            try capture(workspace, name: "add-tab-hover-" + name)
        }
        let count = workspace.layout.tabs.count
        add.performClick(nil); try await settle(workspace)
        XCTAssertEqual(workspace.layout.tabs.count, count + 1)
        XCTAssertNotNil(workspace.selectedTabID.flatMap { workspace.tab($0)?.home })
        XCTAssertFalse(add.hoverFeedback.isHovered) // The wrapped old control was removed by refresh.
        let first = try XCTUnwrap(workspace.layout.tabs.first)
        workspace.splitTab(first, edge: .right); try await settle(workspace)
        XCTAssertEqual(workspace.panes.count, 2)
        for pane in workspace.panes.values {
            let add = try XCTUnwrap(descendants(pane.tabBar).compactMap { $0 as? ActionButton }.first { $0.identifier?.rawValue == "Docklark.AddTab" })
            XCTAssertEqual(add.alignmentRect(forFrame: add.frame).minY, 3, accuracy: 0.1)
            XCTAssertEqual(pane.tabBar.bounds.height, 30, accuracy: 0.1)
            XCTAssertTrue(pane.tabButtons.allSatisfy { abs($0.bounds.height - 28) < 0.1 })
        }
    }

    func testQuickStartHoverReconcilesScrollingReloadHidingResizeAndPreservesClicks() async throws {
        let workspace = try fixture()
        for index in 0..<10 {
            let profile = ConnectionProfile(name: "历史连接 \(index)", host: "host-\(index).example.invalid", username: "offline")
            XCTAssertTrue(workspace.store.upsert(profile)); workspace.recents.record(profile, catalog: workspace.store.value)
        }
        let home = try XCTUnwrap(workspace.selectedTabID.flatMap { workspace.tab($0)?.home })
        workspace.window?.setContentSize(NSSize(width: 850, height: 650)); try await settle(workspace)
        let scroll = try XCTUnwrap(descendants(home.view).compactMap { $0 as? NSScrollView }.first)
        func tiles() -> [ActionButton] {
            descendants(home.view).compactMap { $0 as? ActionButton }.filter { $0.identifier?.rawValue.hasPrefix("Docklark.Home.Connection.") == true }.sorted {
                $0.frame.minY == $1.frame.minY ? $0.frame.minX < $1.frame.minX : $0.frame.minY < $1.frame.minY
            }
        }
        let first = try XCTUnwrap(tiles().first), point = point(at: first)
        let manage = try XCTUnwrap(descendants(home.view).compactMap { $0 as? ActionButton }.first { $0.toolTip == L10n.text("common.connection_manager") })
        let responder = workspace.window?.firstResponder
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            workspace.window?.appearance = NSAppearance(named: appearance)
            home.hoverLocation = { _ in point }; home.reconcileButtonHover()
            XCTAssertTrue(first.hoverFeedback.isHovered); XCTAssertEqual(tiles().filter { $0.hoverFeedback.isHovered }.count, 1)
            XCTAssertEqual(first.layer?.cornerRadius, 5)
            XCTAssertEqual(first.layer?.backgroundColor?.alpha ?? 0, 0.13, accuracy: 0.001)
            try capture(workspace, name: "quick-start-history-hover-" + name)
            let folderPoint = self.point(at: manage)
            home.hoverLocation = { _ in folderPoint }; home.reconcileButtonHover()
            XCTAssertTrue(manage.hoverFeedback.isHovered); XCTAssertFalse(first.hoverFeedback.isHovered)
            XCTAssertTrue(workspace.window?.firstResponder === responder)
            try capture(workspace, name: "quick-start-folder-hover-" + name)
        }
        workspace.window?.setContentSize(NSSize(width: 850, height: 460)); try await settle(workspace)
        let stationary = self.point(at: first)
        home.hoverLocation = { _ in stationary }; home.reconcileButtonHover(); XCTAssertTrue(first.hoverFeedback.isHovered)
        scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: 76)); scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertFalse(first.hoverFeedback.isHovered); XCTAssertEqual(tiles().filter { $0.hoverFeedback.isHovered }.count, 1)
        first.mouseEntered(with: NSEvent()); first.updateTrackingAreas()
        XCTAssertFalse(first.hoverFeedback.isHovered)
        home.reload(); XCTAssertFalse(first.hoverFeedback.isHovered)
        let replacement = try XCTUnwrap(tiles().first { $0.hoverFeedback.isHovered })
        home.view.isHidden = true; XCTAssertFalse(replacement.hoverFeedback.isHovered)
        home.view.isHidden = false; home.reconcileButtonHover()
        XCTAssertEqual(tiles().filter { $0.hoverFeedback.isHovered }.count, 1)
        workspace.window?.setContentSize(NSSize(width: 1000, height: 700)); try await settle(workspace)
        XCTAssertLessThanOrEqual(tiles().filter { $0.hoverFeedback.isHovered }.count, 1)
        var managed = 0; workspace.onManageConnections = { managed += 1 }
        manage.performClick(nil); XCTAssertEqual(managed, 1)
        let connect = try XCTUnwrap(tiles().first), name = String(connect.title.split(separator: "\n").first ?? "")
        connect.performClick(nil)
        XCTAssertEqual(workspace.selected?.profile.name, name); XCTAssertFalse(workspace.hasRunningSession)
        XCTAssertFalse(connect.hoverFeedback.isHovered)
    }
}
