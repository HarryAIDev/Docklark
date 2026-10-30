import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import Docklark

@MainActor
final class TerminalViewportIntegrationTests: XCTestCase {
    func testWindowAndSplitResizeKeepOutputAgainstEachPaneBottom() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        let window = try XCTUnwrap(workspace.window)
        defer { window.close(); try? FileManager.default.removeItem(at: directory) }
        window.setContentSize(NSSize(width: 1000, height: 740))
        var sessions: [SSHSession] = []
        for name in ["上方终端", "下方终端"] {
            workspace.open(ConnectionProfile(name: name, host: "example.invalid", username: "offline"), startImmediately: false)
            sessions.append(try XCTUnwrap(workspace.selected))
        }
        workspace.splitTab(sessions[0].id, edge: .bottom)
        window.contentView?.layoutSubtreeIfNeeded()
        for session in sessions {
            session.terminal.suspendsRenderingWhenNotVisible = false
            session.terminal.feed(text: (0..<100).map { "history \($0) 中文\r\n" }.joined() + "offline> draft 中文😀")
            session.terminal.frameTick()
        }
        let histories = sessions.map { $0.terminal.getBufferAsData() }
        func checkBottom() {
            window.contentView?.layoutSubtreeIfNeeded()
            for (index, session) in sessions.enumerated() {
                let terminal = session.terminal
                terminal.frameTick()
                XCTAssertEqual(terminal.caretView.frame.minY, 0, accuracy: 0.001)
                XCTAssertEqual(terminal.getBufferAsData(), histories[index])
                let hit = terminal.calculateMouseHit(at: CGPoint(x: 1, y: terminal.cellDimension.height / 2))
                XCTAssertEqual(hit.grid.row, terminal.withTerminal { $0.buffer.yBase + $0.buffer.y })
            }
        }
        for height in stride(from: 740.0, through: 760, by: 1) {
            window.setContentSize(NSSize(width: 1000, height: height)); checkBottom()
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let split = try XCTUnwrap(descendants(workspace.layoutContainer).compactMap { $0 as? NSSplitView }.first)
        sessions.forEach { $0.terminal.beginInteractiveResize() }
        let initial = split.arrangedSubviews[0].frame.height
        for delta in stride(from: CGFloat(0), through: 35, by: 1) {
            split.setPosition(initial + delta, ofDividerAt: 0); checkBottom()
        }
        sessions.forEach { $0.terminal.endInteractiveResize() }
        checkBottom()
        if let path = UITestEvidence.directory, let root = window.contentView {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            window.makeKeyAndOrderFront(nil)
            for session in sessions { session.terminal.needsDisplay = true; session.terminal.frameTick() }
            try await Task.sleep(for: .milliseconds(200))
            root.displayIfNeeded()
            let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(window.windowNumber),
                URL(fileURLWithPath: path).appendingPathComponent("terminal-bottom-aligned-split.png").path]
            try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
        }
    }
}
