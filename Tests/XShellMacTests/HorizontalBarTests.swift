import AppKit
import XCTest
@testable import XShellMac

@MainActor
final class HorizontalBarTests: XCTestCase {
    func testTabsRemainAdjacentAndOverflowCanScroll() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let bar = HorizontalBar()
        content.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.topAnchor.constraint(equalTo: content.topAnchor)
        ])
        let buttons = (1...3).map { ActionButton("会话 \($0)") {} }
        bar.replace(buttons)
        window.makeKeyAndOrderFront(nil)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        content.layoutSubtreeIfNeeded()
        for i in 1..<buttons.count {
            let gap = buttons[i].frame.minX - buttons[i - 1].frame.maxX
            XCTAssertGreaterThanOrEqual(gap, 0)
            XCTAssertLessThan(gap, 12, "Tab groups must not spread across the viewport.")
        }
        XCTAssertLessThan(buttons.last!.frame.maxX, bar.bounds.width / 2)
        let many = (1...30).map { ActionButton("服务器 \($0)") {} }
        bar.replace(many)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(bar.row.bounds.width, bar.contentView.bounds.width)
        XCTAssertEqual(bar.row.arrangedSubviews.count, many.count + 1)
    }
}
