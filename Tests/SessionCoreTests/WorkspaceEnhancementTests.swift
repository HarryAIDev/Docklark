import XCTest
@testable import SessionCore

final class WorkspaceEnhancementTests: XCTestCase {
    func testArrangementRetainsGroupsSelectionsAndActivePaneThenMerges() {
        var layout = WorkspaceLayout()
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        layout.insert(a, in: layout.activePane); layout.insert(b, in: layout.activePane)
        layout.insert(c, in: layout.activePane, edge: .right)
        layout.insert(d, in: layout.activePane, edge: .bottom)
        let groups = layout.panes, active = layout.activePane
        for mode in [WorkspaceArrangement.columns, .rows, .grid] {
            XCTAssertTrue(layout.arrange(mode, width: 1600, height: 1000))
            XCTAssertEqual(layout.panes, groups); XCTAssertEqual(layout.activePane, active)
        }
        let before = layout
        XCTAssertFalse(layout.arrange(.columns, width: 600, height: 600)); XCTAssertEqual(layout, before)
        XCTAssertFalse(layout.arrange(.grid, width: .nan, height: 600)); XCTAssertEqual(layout, before)
        XCTAssertTrue(layout.arrange(.merged, width: 600, height: 600))
        XCTAssertEqual(layout.panes.count, 1); XCTAssertEqual(layout.tabs, [a, b, c, d])
        XCTAssertEqual(layout.activePane, active); XCTAssertEqual(layout.pane(active)?.selected, d)
    }
    func testGridAdaptsToNarrowWindowAndReorderPreservesSelection() {
        var layout = WorkspaceLayout()
        let a = UUID(), b = UUID(), c = UUID()
        layout.insert(a, in: layout.activePane); layout.insert(b, in: layout.activePane)
        let group = layout.activePane
        XCTAssertTrue(layout.reorder([b, a], in: group)); XCTAssertEqual(layout.pane(group)?.selected, b)
        let before = layout
        XCTAssertFalse(layout.reorder([a, a], in: group)); XCTAssertEqual(layout, before)
        layout.insert(c, in: group, edge: .right)
        XCTAssertTrue(layout.arrange(.grid, width: 300, height: 500))
        XCTAssertEqual(layout.root.minimumSize.width, 260)
        XCTAssertEqual(layout.root.minimumSize.height, 401)
    }
    func testNewScopesKeepRawValuesAndFilterByPaneAndVisibility() {
        XCTAssertEqual(CommandSendScope.selectedSessions.rawValue, 3)
        let window = UUID(), otherWindow = UUID(), pane = UUID(), otherPane = UUID(), generation = UUID()
        let a = UUID(), b = UUID(), c = UUID(), local = UUID(), other = UUID()
        func recipient(_ id: UUID, pane: UUID, visible: Bool, remote: Bool = true, owner: UUID? = nil, ready: Bool = true) -> CommandRecipient {
            CommandRecipient(sessionID: id, windowID: owner ?? window, generation: generation, isRemote: remote,
                             canSend: ready, paneID: pane, isVisible: visible)
        }
        let candidates = [recipient(a, pane: pane, visible: true), recipient(b, pane: pane, visible: false),
                          recipient(c, pane: otherPane, visible: true), recipient(local, pane: pane, visible: true, remote: false),
                          recipient(other, pane: pane, visible: true, owner: otherWindow)]
        func plan(_ scope: CommandSendScope, _ values: [CommandRecipient]) -> CommandDeliveryPlan {
            CommandDeliveryPlan(scope: scope, windowID: window, activeSession: a, selected: [], candidates: values, activePane: pane)
        }
        XCTAssertEqual(Set(plan(.currentPane, candidates).recipients.map(\.sessionID)), [a, b])
        XCTAssertEqual(Set(plan(.visibleSessions, candidates).recipients.map(\.sessionID)), [a, c])
        let busy = [recipient(a, pane: pane, visible: true), recipient(b, pane: pane, visible: false, ready: false)]
        XCTAssertFalse(plan(.currentPane, busy).canSend)
        XCTAssertFalse(plan(.visibleSessions, candidates).canDeliver(comparedWith: plan(.visibleSessions, busy)))
        XCTAssertFalse(CommandDeliveryPlan(scope: .currentPane, windowID: window, activeSession: a, selected: [], candidates: candidates).canSend)
    }
}
