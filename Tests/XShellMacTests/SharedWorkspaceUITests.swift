#if os(macOS)
import AppKit
import Foundation
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SharedWorkspaceUITests: XCTestCase {
    private func workspace() throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let window = SessionWindowController(store: store, allowsConnections: false,
                                             recents: RecentConnectionsStore(persists: false))
        addTeardownBlock { @MainActor in window.window?.close(); try? FileManager.default.removeItem(at: directory) }
        window.showWindow(nil); window.window?.styleMask.remove(.titled)
        window.window?.setContentSize(NSSize(width: 1280, height: 820))
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return window
    }
    private func add(_ name: String, to workspace: SessionWindowController) throws -> SSHSession {
        workspace.open(ConnectionProfile(name: name, host: "example.invalid", username: "offline"), startImmediately: false)
        return try XCTUnwrap(workspace.selected)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func settle(_ workspace: SessionWindowController) async throws {
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    func testNestedSplitsHaveExactlyOneComposerOutsidePanes() async throws {
        let w = try workspace(), a = try add("A", to: w), b = try add("B", to: w), c = try add("C", to: w)
        let pane = w.layout.activePane
        try await settle(w)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: w, to: w, pane: pane, edge: .right))
        try await settle(w)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(c.id, from: w, to: w, pane: pane, edge: .bottom))
        try await settle(w)
        let root = try XCTUnwrap(w.window?.contentView)
        XCTAssertEqual(descendants(root).compactMap { $0 as? CommandComposerView }.count, 1)
        XCTAssertEqual(w.panes.count, 3)
        for pane in w.panes.values {
            XCTAssertTrue(pane.composer === w.commandController.composer)
            XCTAssertFalse(descendants(pane.view).contains { $0 is CommandComposerView })
            XCTAssertFalse(descendants(pane.view).compactMap { $0 as? NSTextField }.contains { $0.stringValue.hasPrefix("目标：") })
        }
        XCTAssertTrue(w.session(a.id) === a)
        XCTAssertEqual(w.commandController.view.frame.height, 38, accuracy: 0.5)
        XCTAssertEqual(w.commandController.quickCommandsBar.frame.height, 34, accuracy: 0.5)
    }
    func testEachIndependentWindowOwnsItsOwnComposerAndSelection() throws {
        let first = try workspace(), second = try workspace()
        let a = try add("A", to: first), b = try add("B", to: second)
        first.commandController.workspaceProvider = { [weak first, weak second] in [first, second].compactMap { $0 } }
        first.commandController.setScope(.selectedSessions)
        first.commandController.setSelectedSessions([a.id, b.id])
        XCTAssertEqual(Set(try XCTUnwrap(first.commandController.currentPlan()).recipients.map(\.sessionID)), [a.id, b.id])
        XCTAssertTrue(second.commandController.selectedSessionIDs.isEmpty)
        XCTAssertFalse(first.commandController.composer === second.commandController.composer)
        XCTAssertEqual(second.commandController.scope, .activeSession)
        XCTAssertFalse(first.hasRunningSession); XCTAssertFalse(second.hasRunningSession)
    }
    func testActiveDraftInvalidatesButExplicitDraftStaysPinnedAcrossTabSwitch() throws {
        let w = try workspace(), a = try add("A", to: w), b = try add("B", to: w)
        let controller = w.commandController
        w.select(a.id); controller.composer.string = "must-not-reach-B"
        w.select(b.id); XCTAssertTrue(controller.composer.string.isEmpty)
        controller.setScope(.selectedSessions); controller.setSelectedSessions([a.id])
        controller.composer.string = "draft-for-A"
        w.select(a.id); w.select(b.id)
        XCTAssertEqual(controller.composer.string, "draft-for-A")
        XCTAssertEqual(try XCTUnwrap(controller.currentPlan()).recipients.map(\.sessionID), [a.id])
    }
    func testClosingExplicitTargetDisablesWholePlanWithoutSelectingAnother() throws {
        let first = try workspace(), second = try workspace()
        let a = try add("A", to: first), b = try add("B", to: second)
        first.commandController.workspaceProvider = { [weak first, weak second] in [first, second].compactMap { $0 } }
        first.commandController.setScope(.selectedSessions); first.commandController.setSelectedSessions([a.id, b.id])
        first.commandController.composer.string = "old-draft"
        second.window?.close()
        let plan = try XCTUnwrap(first.commandController.currentPlan())
        XCTAssertTrue(plan.hasMissingSelection); XCTAssertFalse(plan.canSend)
        XCTAssertTrue(first.commandController.composer.string.isEmpty)
        XCTAssertEqual(first.commandController.selectedSessionIDs, [a.id, b.id])
    }
    func testDividerCanResizeBelowOldWidthAndKeyboardCanAdjustIt() async throws {
        let w = try workspace(), a = try add("A", to: w), b = try add("B", to: w)
        let pane = w.layout.activePane
        try await settle(w)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.id, from: w, to: w, pane: pane, edge: .right))
        try await settle(w)
        let split = try XCTUnwrap(descendants(w.layoutContainer).compactMap { $0 as? NSSplitView }.first)
        split.setPosition(300, ofDividerAt: 0); try await settle(w)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, 300, accuracy: 2)
        let handle = try XCTUnwrap(descendants(split).compactMap { $0 as? SplitDividerHandle }.first)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: w.window!.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
        handle.keyDown(with: event); try await settle(w)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, 310, accuracy: 2)
        XCTAssertEqual(handle.frame.width, 12, accuracy: 0.5)
        XCTAssertTrue(w.session(a.id) === a); XCTAssertTrue(w.session(b.id) === b)
    }
    func testManualSSHStoresTypedResolvedEndpointAndOldPayloadsRemainDecodable() throws {
        let invocation = try XCTUnwrap(ManualSSHInvocation(arguments: ["some-alias"], directory: "/tmp",
            resolvedConfiguration: "hostname actual.example\nuser operator\nport 2222\n"))
        XCTAssertEqual(invocation.resolvedHost, "actual.example")
        XCTAssertEqual(invocation.resolvedPort, 2222); XCTAssertEqual(invocation.resolvedUsername, "operator")
        let data = try JSONEncoder().encode(invocation)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for field in ["resolvedHost", "resolvedPort", "resolvedUsername"] { object.removeValue(forKey: field) }
        let older = try JSONDecoder().decode(ManualSSHInvocation.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.resolvedHost); XCTAssertNil(older.resolvedPort); XCTAssertNil(older.resolvedUsername)
    }
}
#endif
