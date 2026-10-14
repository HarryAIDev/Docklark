import Foundation
import XCTest
@testable import SessionCore

final class WorkspaceSplitSizingTests: XCTestCase {
    func testPaneMinimaNoLongerIncludePerPaneComposer() {
        let minimum = WorkspaceNode.pane(WorkspacePane()).minimumSize
        XCTAssertEqual(minimum.width, 260); XCTAssertEqual(minimum.height, 200)
    }
    func testNestedMinimaAccountForDividerAndOrientation() {
        let pane = WorkspaceNode.pane(WorkspacePane())
        let vertical = WorkspaceNode.split(id: UUID(), horizontal: true, ratio: 0.5, first: pane, second: pane)
        let nested = WorkspaceNode.split(id: UUID(), horizontal: false, ratio: 0.5, first: vertical, second: pane)
        XCTAssertEqual(vertical.minimumSize.width, 521); XCTAssertEqual(vertical.minimumSize.height, 200)
        XCTAssertEqual(nested.minimumSize.width, 521); XCTAssertEqual(nested.minimumSize.height, 401)
    }
    func testDividerSupportsBothDirectionsAndStaysWithinUsableBounds() {
        for proposed in [0.0, 1, 259, 260, 350, 500, 900, 2000] {
            let value = WorkspaceSplitSizing.position(proposed: proposed, available: 999, firstMinimum: 260, secondMinimum: 260)
            XCTAssertGreaterThanOrEqual(value, 260); XCTAssertLessThanOrEqual(value, 739)
        }
        XCTAssertEqual(WorkspaceSplitSizing.position(proposed: 350, available: 999, firstMinimum: 260, secondMinimum: 260), 350)
    }
    func testInvalidGeometryDoesNotProduceNaNOrNegativeSizes() {
        for proposed in [Double.nan, .infinity, -.infinity, -100] {
            XCTAssertTrue(WorkspaceSplitSizing.position(proposed: proposed, available: 1000, firstMinimum: 260, secondMinimum: 260).isFinite)
        }
        for space in [Double.nan, .infinity, -1, 0] {
            XCTAssertEqual(WorkspaceSplitSizing.position(proposed: 100, available: space, firstMinimum: 260, secondMinimum: 260), 0)
        }
    }
    func testDefensiveUndersizeDoesNotPushSecondPaneOutsideCanvas() {
        let result = WorkspaceSplitSizing.position(proposed: 1000, available: 300, firstMinimum: 260, secondMinimum: 520)
        XCTAssertEqual(result, 100, accuracy: 0.001)
    }
    func testRatioChangesAndMovesKeepAllTabIdentities() {
        var layout = WorkspaceLayout()
        let pane = layout.activePane, a = UUID(), b = UUID(), c = UUID()
        XCTAssertTrue(layout.insert(a, in: pane)); XCTAssertTrue(layout.insert(b, in: pane))
        XCTAssertTrue(layout.insert(c, in: pane))
        XCTAssertTrue(layout.move(b, to: pane, edge: .right))
        guard case .split(let id, _, _, _, _) = layout.root else { return XCTFail("Expected split") }
        layout.setRatio(0.3, for: id)
        XCTAssertTrue(layout.move(c, to: pane, at: 0))
        guard case .split(_, _, let ratio, _, _) = layout.root else { return XCTFail("Split disappeared") }
        XCTAssertEqual(ratio, 0.3); XCTAssertEqual(Set(layout.tabs), [a,b,c])
    }
}
