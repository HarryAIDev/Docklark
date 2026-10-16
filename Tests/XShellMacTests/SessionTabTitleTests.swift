import XCTest
import SessionCore
@testable import XShellMac

final class SessionTabTitleTests: XCTestCase {
    private func target(host: String = "server.example", port: Int = 22, username: String = "tester") throws -> SessionTabTitle.Target {
        .init(configuration: try SSHLaunchConfiguration(host: host, port: String(port), username: username))
    }
    func testSameEndpointKeepsCustomNameAndTerminalTitleAcrossProfileAndManualConnections() throws {
        var title = SessionTabTitle(name: "收藏名称", target: try target())
        title.updateTerminalTitle("远端标题"); title.customName = "人工名称"
        let invocation = try XCTUnwrap(ManualSSHInvocation(arguments: ["alias"], directory: "/tmp",
            resolvedConfiguration: "hostname SERVER.example\nport 22\nuser tester\n"))
        title.connected(name: invocation.endpoint, target: .init(invocation: invocation))
        XCTAssertEqual(title.displayName, "人工名称")
        XCTAssertEqual(title.title(showTerminalTitle: true), "人工名称")
        title.customName = nil
        XCTAssertEqual(title.title(showTerminalTitle: true), "远端标题")
        XCTAssertEqual(title.title(showTerminalTitle: false), invocation.endpoint)
    }
    func testAnyEndpointComponentChangeClearsPreviousCustomAndTerminalTitles() throws {
        for destination in [try target(host: "other.example"), try target(port: 2222), try target(username: "other")] {
            var title = SessionTabTitle(name: "旧收藏", target: try target())
            title.customName = "人工名称"; title.updateTerminalTitle("旧远端标题")
            title.connected(name: "新收藏", target: destination)
            XCTAssertEqual(title.displayName, "新收藏")
            XCTAssertEqual(title.title(showTerminalTitle: true), "新收藏")
            XCTAssertTrue(title.terminalTitle.isEmpty)
        }
    }
    func testTerminalTitleSanitizationAndEmptyTitleFallBackToConfirmedName() throws {
        var title = SessionTabTitle(name: "收藏名称", target: try target())
        XCTAssertTrue(title.updateTerminalTitle(" \u{1b}远端标题\n "))
        XCTAssertEqual(title.title(showTerminalTitle: true), "远端标题")
        XCTAssertFalse(title.updateTerminalTitle("远端标题"))
        XCTAssertTrue(title.updateTerminalTitle("\n\u{1b}"))
        XCTAssertEqual(title.title(showTerminalTitle: true), "收藏名称")
    }
}
