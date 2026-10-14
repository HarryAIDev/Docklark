import Foundation
import XCTest
@testable import SessionCore

final class CommandRoutingTests: XCTestCase {
    private let window = UUID(), otherWindow = UUID(), a = UUID(), b = UUID(), local = UUID(), generation = UUID()
    private func recipient(_ id: UUID, other: Bool = false, remote: Bool = true, ready: Bool = true, generation: UUID? = nil) -> CommandRecipient {
        CommandRecipient(sessionID: id, windowID: other ? otherWindow : window, generation: generation ?? self.generation, isRemote: remote, canSend: ready)
    }
    private func plan(_ scope: CommandSendScope, selected: Set<UUID> = [], candidates: [CommandRecipient]? = nil) -> CommandDeliveryPlan {
        CommandDeliveryPlan(scope: scope, windowID: window, activeSession: a, selected: selected,
                            candidates: candidates ?? [recipient(a), recipient(b, other: true), recipient(local, remote: false)])
    }
    func testDefaultScopeContainsOnlyActiveSession() {
        XCTAssertEqual(plan(.activeSession).recipients.map(\.sessionID), [a])
        XCTAssertTrue(plan(.activeSession).canSend)
        XCTAssertFalse(plan(.activeSession).requiresConfirmation)
    }
    func testCurrentWindowExcludesOtherWindowsAndLocalShells() {
        XCTAssertEqual(plan(.currentWindow).recipients.map(\.sessionID), [a])
        XCTAssertTrue(plan(.currentWindow).requiresConfirmation)
    }
    func testAllWindowsIncludesRemoteBackgroundTabsButNotLocalShells() {
        XCTAssertEqual(Set(plan(.allWindows).recipients.map(\.sessionID)), [a, b])
        XCTAssertTrue(plan(.allWindows).requiresConfirmation)
    }
    func testExplicitSelectionSupportsLocalAndRemoteWithoutFocusRetargeting() {
        let selected = plan(.selectedSessions, selected: [local, b])
        XCTAssertEqual(Set(selected.recipients.map(\.sessionID)), [local, b])
        XCTAssertTrue(selected.canSend); XCTAssertTrue(selected.requiresConfirmation)
    }
    func testEmptySelectionAndMissingSelectedTargetsCannotSend() {
        XCTAssertFalse(plan(.selectedSessions).canSend)
        let partial = plan(.selectedSessions, selected: [a, UUID()])
        XCTAssertTrue(partial.hasMissingSelection); XCTAssertFalse(partial.canSend)
        XCTAssertEqual(partial.recipients.map(\.sessionID), [a])
    }
    func testBusyRecipientBlocksWholeBroadcastRatherThanSilentlySkipping() {
        let old = plan(.allWindows)
        let busy = plan(.allWindows, candidates: [recipient(a), recipient(b, other: true, ready: false)])
        XCTAssertEqual(busy.recipients.count, 2); XCTAssertFalse(busy.canSend)
        XCTAssertTrue(old.hasSameTargets(as: busy)); XCTAssertFalse(old.canDeliver(comparedWith: busy))
    }
    func testReconnectInvalidatesApprovedPlan() {
        let old = plan(.allWindows)
        let changed = plan(.allWindows, candidates: [recipient(a), recipient(b, other: true, generation: UUID())])
        XCTAssertFalse(old.hasSameTargets(as: changed)); XCTAssertFalse(old.canDeliver(comparedWith: changed))
    }
    func testNewAndClosedSessionsInvalidateApprovedBroadcast() {
        let old = plan(.allWindows)
        XCTAssertFalse(old.canDeliver(comparedWith: plan(.allWindows, candidates: [recipient(a)])))
        XCTAssertFalse(old.canDeliver(comparedWith: plan(.allWindows, candidates: [recipient(a), recipient(b, other: true), recipient(UUID())])))
    }
    func testScopeChangeRequiresFreshConfirmationEvenForSameRecipients() {
        XCTAssertFalse(plan(.activeSession).canDeliver(comparedWith: plan(.currentWindow)))
    }
    func testTabMovePreservesAnExplicitTargetInsteadOfChoosingReplacement() {
        let old = plan(.selectedSessions, selected: [a])
        let moved = plan(.selectedSessions, selected: [a], candidates: [recipient(a, other: true), recipient(b)])
        XCTAssertTrue(old.canDeliver(comparedWith: moved))
        XCTAssertFalse(plan(.activeSession).canDeliver(comparedWith: plan(.activeSession, candidates: [recipient(a, other: true)])))
    }
    func testDuplicateCandidatesCannotDeliverTwiceAndOrderingIsStable() {
        let once = plan(.allWindows)
        let duplicate = plan(.allWindows, candidates: [recipient(b, other: true), recipient(a), recipient(a)])
        XCTAssertEqual(duplicate.recipients.count, 2); XCTAssertTrue(once.canDeliver(comparedWith: duplicate))
    }
    func testReadinessRecoveryKeepsDraftIdentityButRestoresSend() {
        let busy = plan(.activeSession, candidates: [recipient(a, ready: false)])
        XCTAssertTrue(busy.hasSameTargets(as: plan(.activeSession)))
        XCTAssertFalse(busy.canSend); XCTAssertTrue(plan(.activeSession).canSend)
    }
    func testStartPageHasNoImplicitFallbackTarget() {
        let p = CommandDeliveryPlan(scope: .activeSession, windowID: window, activeSession: nil, selected: [], candidates: [recipient(a)])
        XCTAssertFalse(p.canSend); XCTAssertTrue(p.recipients.isEmpty)
    }
}
