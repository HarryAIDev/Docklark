import XCTest
@testable import SessionCore

final class AIHistorySummaryTests: XCTestCase {
    func testSearchMatchesTitleHostModelAndRecentMessagesWithoutKeepingFullConversation() {
        var conversation = AIConversation(profileID: nil, endpoint: "operator@host", title: "磁盘巡检")
        conversation.selectedModel = "fixture-model"
        conversation.messages = [.init(role: .user, text: "查看 NGINX 服务"), .init(role: .assistant, text: "nginx 正常，Café")]
        let summary = AIHistorySummary(conversation)
        XCTAssertTrue(summary.matches("磁盘")); XCTAssertTrue(summary.matches("nginx cafe")); XCTAssertTrue(summary.matches("host fixture-model"))
        XCTAssertFalse(summary.matches("不存在的内容")); XCTAssertTrue(summary.conversation.messages.isEmpty)
        XCTAssertEqual(conversation.messages.count, 2)
    }
    func testSearchIsBoundedToRecentContentAndRedactsPreviews() {
        var conversation = AIConversation(profileID: nil, endpoint: "host", title: "title")
        conversation.messages = [.init(role: .user, text: "OLD_ONLY_MARKER")]
        conversation.messages += (0..<14).map { .init(role: .assistant, text: "recent \($0)" + String(repeating: ".", count: 1600) + "TAIL_ONLY_MARKER") }
        conversation.messages.append(.init(role: .assistant, text: "password=fixture-only\n新一行"))
        let summary = AIHistorySummary(conversation)
        XCTAssertFalse(summary.matches("OLD_ONLY_MARKER")); XCTAssertFalse(summary.matches("TAIL_ONLY_MARKER"))
        XCTAssertFalse(summary.preview.contains("fixture-only")); XCTAssertTrue(summary.preview.contains("REDACTED")); XCTAssertFalse(summary.preview.contains("\n"))
    }
    func testConnectionFilterRequiresBothProfileAndEndpoint() {
        let profile = UUID(), conversation = AIConversation(profileID: UUID(), endpoint: "same-host", title: "title")
        let summary = AIHistorySummary(conversation)
        XCTAssertFalse(summary.belongs(to: "same-host", profileID: profile))
        XCTAssertFalse(summary.belongs(to: "other-host", profileID: conversation.profileID))
        XCTAssertTrue(summary.belongs(to: "same-host", profileID: conversation.profileID))
    }
}
