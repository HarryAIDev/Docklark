import XCTest
@testable import SessionCore

final class WorkspaceLayoutTests: XCTestCase {
    func testDynamicPaneMinimumsDriveNestedSizesAndArrangementEligibility() {
        var layout = WorkspaceLayout(); let pane = layout.activePane, a = UUID(), b = UUID()
        layout.insert(a, in: pane); layout.insert(b, in: pane)
        XCTAssertTrue(layout.move(b, to: pane, edge: .right))
        let other = layout.activePane
        let minimums: [UUID: (width: Double, height: Double)] = [pane: (130, 105), other: (180, 125)]
        let minimum = layout.root.minimumSize(paneMinimums: minimums)
        XCTAssertEqual(minimum.width, 311); XCTAssertEqual(minimum.height, 125)
        XCTAssertFalse(layout.arrange(.columns, width: 310, height: 125, paneMinimums: minimums))
        XCTAssertTrue(layout.arrange(.columns, width: 311, height: 125, paneMinimums: minimums))
        XCTAssertTrue(layout.arrange(.grid, width: 180, height: 231, paneMinimums: minimums))
        XCTAssertEqual(layout.root.minimumSize(paneMinimums: minimums).height, 231)
        XCTAssertEqual(Set(layout.tabs), Set([a, b]))
    }
    func testReorderingPreservesSelectionAndRejectsDuplicates() {
        var layout = WorkspaceLayout(); let pane = layout.activePane
        let ids = (0..<4).map { _ in UUID() }
        for id in ids { XCTAssertTrue(layout.insert(id, in: pane)) }
        XCTAssertTrue(layout.move(ids[0], to: pane, at: 3))
        XCTAssertEqual(layout.tabs, [ids[1], ids[2], ids[0], ids[3]])
        XCTAssertEqual(layout.pane(pane)?.selected, ids[0])
        XCTAssertFalse(layout.insert(ids[0], in: pane))
        XCTAssertTrue(layout.move(ids[3], to: pane, at: 0))
        XCTAssertEqual(layout.tabs.first, ids[3])
    }
    func testEveryEdgePlacesTheMovedTabOnTheRequestedSide() {
        for edge in PaneEdge.allCases {
            var layout = WorkspaceLayout(); let pane = layout.activePane; let a = UUID(), b = UUID()
            layout.insert(a, in: pane); layout.insert(b, in: pane)
            XCTAssertTrue(layout.move(b, to: pane, edge: edge))
            XCTAssertEqual(layout.panes.count, 2)
            XCTAssertEqual(layout.tabs, edge.before ? [b, a] : [a, b])
            guard case .split(_, let horizontal, let ratio, _, _) = layout.root else { return XCTFail("Expected split") }
            XCTAssertEqual(horizontal, edge.horizontal); XCTAssertEqual(ratio, 0.5)
            let minimumWidth = WorkspaceSplitSizing.minimumWidth
            let minimumHeight = WorkspaceSplitSizing.minimumHeight
            XCTAssertEqual(layout.root.minimumSize.width, edge.horizontal ? minimumWidth * 2 + 1 : minimumWidth)
            XCTAssertEqual(layout.root.minimumSize.height, edge.horizontal ? minimumHeight : minimumHeight * 2 + 1)
        }
    }
    func testNestedSplitsCollapseWithoutLosingNeighborTabsOrRatios() {
        var layout = WorkspaceLayout(); let first = layout.activePane; let a = UUID(), b = UUID(), c = UUID()
        layout.insert(a, in: first); layout.insert(b, in: first); layout.insert(c, in: first)
        layout.move(b, to: first, edge: .right)
        layout.move(c, to: first, edge: .bottom)
        XCTAssertEqual(layout.panes.count, 3); XCTAssertEqual(layout.tabs, [a, c, b])
        if case .split(let id, _, _, _, _) = layout.root { layout.setRatio(0.65, for: id) }
        layout.remove(c)
        XCTAssertEqual(layout.panes.count, 2); XCTAssertEqual(layout.tabs, [a, b])
        if case .split(_, _, let ratio, _, _) = layout.root { XCTAssertEqual(ratio, 0.65) }
        layout.remove(a)
        XCTAssertEqual(layout.panes.count, 1); XCTAssertEqual(layout.tabs, [b])
        XCTAssertNotNil(layout.pane(layout.activePane))
    }
    func testInvalidDestinationsAndSoleTabSelfSplitLeaveLayoutUntouched() {
        var layout = WorkspaceLayout(); let tab = UUID(); layout.insert(tab, in: layout.activePane)
        let before = layout
        XCTAssertFalse(layout.move(tab, to: UUID(), edge: .left))
        XCTAssertFalse(layout.move(tab, to: layout.activePane, edge: .top))
        XCTAssertEqual(layout, before)
        layout.remove(tab); XCTAssertTrue(layout.tabs.isEmpty); XCTAssertEqual(layout.panes.count, 1)
    }
    func testHitRegionsUseNearestEdgeAndLeaveTheCenterForTabs() {
        XCTAssertNil(PaneEdge.at(x: 50, y: 50, width: 100, height: 100))
        XCTAssertEqual(PaneEdge.at(x: 4, y: 20, width: 100, height: 100), .left)
        XCTAssertEqual(PaneEdge.at(x: 94, y: 20, width: 100, height: 100), .right)
        XCTAssertEqual(PaneEdge.at(x: 20, y: 4, width: 100, height: 100), .top)
        XCTAssertEqual(PaneEdge.at(x: 20, y: 97, width: 100, height: 100), .bottom)
        XCTAssertNil(PaneEdge.at(x: -1, y: 3, width: 100, height: 100))
    }
}
