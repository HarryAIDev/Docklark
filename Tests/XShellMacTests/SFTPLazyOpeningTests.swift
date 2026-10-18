import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SFTPLazyOpeningTests: XCTestCase {
    private final class Session: SFTPBrowserSession {
        let id = UUID()
        var inputGeneration = UUID()
        var canOpenSFTP = true
        let endpointLabel = "ops@example.test:22"
        let auxiliaryUnavailableReason: String? = "测试：本地复用尚未就绪"
        var requests = 0
        var windowVisible: () -> Bool = { false }
        var requestedBeforeVisible = false
        var sftpEndpoint: SFTPEndpoint? {
            requests += 1
            requestedBeforeVisible = requestedBeforeVisible || !windowVisible()
            return nil // Never launch SSH or contact a server in these UI tests.
        }
    }
    private func settle() async { for _ in 0..<30 { await Task.yield() } }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func testWindowAppearsBeforeEndpointPreparationAndFailureKeepsItOpen() async throws {
        _ = NSApplication.shared
        let session = Session()
        let browser = SFTPBrowserWindowController(session: session)
        defer { browser.window?.close() }
        let window = try XCTUnwrap(browser.window)
        session.windowVisible = { [weak window] in window?.isVisible == true }
        XCTAssertEqual(session.requests, 0); XCTAssertNil(browser.endpoint)
        browser.present()
        XCTAssertTrue(window.isVisible); XCTAssertEqual(session.requests, 0)
        await settle()
        XCTAssertEqual(session.requests, 1); XCTAssertFalse(session.requestedBeforeVisible)
        XCTAssertTrue(window.isVisible); XCTAssertTrue(browser.isAvailable)
        XCTAssertEqual(browser.connectionError, session.auxiliaryUnavailableReason)
    }
    func testRefreshRetriesMissingEndpointWithoutReopeningWindow() async throws {
        _ = NSApplication.shared
        let session = Session()
        let controller = SFTPBrowserWindowController(session: session)
        defer { controller.window?.close() }
        controller.present(); await settle()
        let root = try XCTUnwrap(controller.window?.contentView)
        let remote = try XCTUnwrap(descendants(root).compactMap { $0 as? SFTPFilePane }.first { $0.remote })
        let refresh = try XCTUnwrap(descendants(remote).compactMap { $0 as? ActionButton }.first { $0.title == L10n.text("sftp_file_pane.refresh") })
        XCTAssertTrue(refresh.isEnabled); refresh.handler?()
        XCTAssertEqual(session.requests, 2)
        XCTAssertTrue(controller.window?.isVisible == true)
        XCTAssertTrue(controller.isAvailable)
    }
    func testCloseBeforeDeferredPreparationCancelsIt() async throws {
        _ = NSApplication.shared
        let session = Session()
        let controller = SFTPBrowserWindowController(session: session)
        controller.present(); controller.window?.close()
        await settle()
        XCTAssertEqual(session.requests, 0); XCTAssertFalse(controller.isAvailable)
    }
    func testReconnectBeforeDeferredPreparationNeverTargetsNewGeneration() async throws {
        _ = NSApplication.shared
        let session = Session()
        let controller = SFTPBrowserWindowController(session: session)
        defer { controller.window?.close() }
        controller.present(); session.inputGeneration = UUID()
        await settle()
        XCTAssertEqual(session.requests, 0); XCTAssertFalse(controller.isAvailable)
        XCTAssertNil(controller.endpoint)
    }
    func testRepeatedPresentDoesNotScheduleDuplicatePreparation() async throws {
        _ = NSApplication.shared
        let session = Session()
        let controller = SFTPBrowserWindowController(session: session)
        defer { controller.window?.close() }
        controller.present(); controller.present(); await settle()
        XCTAssertEqual(session.requests, 1)
        controller.present(); await settle()
        XCTAssertEqual(session.requests, 1)
    }
    func testTerminalDirectoryRequestCoalescesWithDeferredInitialNavigation() async throws {
        _ = NSApplication.shared
        let session = Session()
        let controller = SFTPBrowserWindowController(session: session)
        defer { controller.window?.close() }
        controller.present()
        controller.navigateToTerminalDirectory("/tmp/review-directory")
        XCTAssertEqual(session.requests, 0)
        await settle()
        XCTAssertEqual(session.requests, 1)
        XCTAssertTrue(controller.window?.isVisible == true)
    }
}
