import Foundation
import XCTest
@testable import SessionCore

final class AIRequestTimelineTests: XCTestCase {
    func testCompactionKeepsCurrentTaskAndUpdatesTogetherWithCompleteToolPairs() throws {
        let call = AIToolCall(id: "c1", name: "get_disk_usage", arguments: "{}")
        let payload = Data(#"[{"type":"function_call","call_id":"c1","name":"get_disk_usage","arguments":"{}"},{"type":"reasoning","encrypted_content":"opaque"}]"#.utf8)
        var timeline = AIRequestTimeline(messages: [.init(role: .user, text: String(repeating: "old", count: 2000)), .init(role: .assistant, text: "old answer"), .init(role: .user, text: "CURRENT_TASK")])
        timeline.append(.init(turn: .init(calls: [call], payload: payload), results: [.init(call: call, output: "ACTUAL_RECEIPT")]))
        var update = AIMessage(role: .user, text: "LATEST_UPDATE"); update.delivery = .sent; timeline.append(update)
        try timeline.fit(system: "system", budget: 1400)
        XCTAssertEqual(timeline.entries.count, 3)
        guard case .message(let first) = timeline.entries[0], case .exchange(let exchange) = timeline.entries[1], case .message(let last) = timeline.entries[2] else { return XCTFail("Incorrect order") }
        XCTAssertEqual(first.text, "CURRENT_TASK"); XCTAssertEqual(last.text, "LATEST_UPDATE")
        XCTAssertEqual(exchange.turn.payload, payload); XCTAssertEqual(exchange.results.first?.call.id, "c1")
    }
    func testUnsentOrUnconfirmedUpdatesAreExcludedFromFutureHistoryRequests() throws {
        var sent = AIMessage(role: .user, text: "sent"); sent.delivery = .sent
        for delivery in [AIMessageDelivery.queued, .sending, .failed, .cancelled] {
            var unsent = AIMessage(role: .user, text: "not sent"); unsent.delivery = delivery
            let result = try AIContextPolicy.requestMessages([sent, unsent], system: "system", budget: 2048)
            XCTAssertEqual(result.messages.map(\.text), ["sent"])
        }
    }
    func testCurrentInputCannotBeSilentlyDroppedToMeetBudget() throws {
        var timeline = AIRequestTimeline(messages: [.init(role: .user, text: "original")])
        var update = AIMessage(role: .user, text: String(repeating: "update", count: 1000)); update.delivery = .sending; timeline.append(update)
        XCTAssertThrowsError(try timeline.fit(system: "system", budget: 1024))
    }
}
