import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class HoverTooltipTests: XCTestCase {
    private var tooltip: HoverTooltipController { HoverTooltipController.shared }
    private func fixture() async throws -> (NSWindow, ActionButton, WorkspaceHoverPopUpButton, NSTextField) {
        _ = NSApplication.shared
        tooltip.dismiss()
        let oldPointer = tooltip.pointerLocation, oldEligibility = tooltip.canPresent
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 480, height: 240),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Docklark · tooltip regression"
        let first = ActionButton("工具栏按钮") {}
        first.frame = NSRect(x: 30, y: 145, width: 120, height: 28)
        first.toolTip = "新建独立窗口  ⌘N"
        let second = WorkspaceHoverPopUpButton(frame: NSRect(x: 190, y: 145, width: 120, height: 28), pullsDown: false)
        second.addItems(withTitles: ["选项一", "选项二"]); second.toolTip = "下拉按钮说明"
        let input = NSTextField(frame: NSRect(x: 30, y: 65, width: 280, height: 26))
        for child in [first, second, input] { window.contentView?.addSubview(child) }
        tooltip.canPresent = { $0 === window && $0.isVisible }
        tooltip.pointerLocation = { _ in NSPoint(x: -100, y: -100) }
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(input)
        try await Task.sleep(for: .milliseconds(80))
        addTeardownBlock { @MainActor [tooltip] in
            tooltip.dismiss(); tooltip.pointerLocation = oldPointer; tooltip.canPresent = oldEligibility
            window.close()
        }
        return (window, first, second, input)
    }
    private func point(at view: NSView) -> NSPoint { view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil) }
    private func hover(_ view: NSView) {
        let point = point(at: view); tooltip.pointerLocation = { _ in point }; tooltip.updatePointer(in: view.window)
    }
    private func waitForTooltip() async throws { try await Task.sleep(for: .milliseconds(380)) }
    private func captureTooltip(named name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let panel = tooltip.tooltipWindow else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        panel.contentView?.displayIfNeeded()
        let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(panel.windowNumber), directory + "/" + name + ".png"]
        try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
    }

    func testDynamicContentIsResolvedAfterDelayAndUpdatedWithoutRestartingHover() async throws {
        let (window, button, _, _) = try await fixture()
        var value = "before"
        button.tooltipFeedback.textProvider = { value }
        hover(button)
        value = "after focus change"
        try await waitForTooltip()
        XCTAssertEqual(tooltip.displayedText, value)
        let responder = window.firstResponder
        value = "current action"
        tooltip.updatePointer(in: window)
        XCTAssertEqual(tooltip.displayedText, value)
        XCTAssertTrue(window.firstResponder === responder)
    }
    func testOversizedTooltipHasVisibleEllipsisAndFitsScreen() async throws {
        let (_, button, _, _) = try await fixture()
        button.toolTip = String(repeating: "echo multiline command\n", count: 1000)
        hover(button); try await waitForTooltip()
        let panel = try XCTUnwrap(tooltip.tooltipWindow)
        let field = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertTrue(field.stringValue.hasSuffix("…"))
        XCTAssertLessThan(field.stringValue.count, button.toolTip!.count)
        XCTAssertLessThanOrEqual(panel.frame.height, try XCTUnwrap(panel.screen).visibleFrame.height)
    }

    func testTooltipWaits300MillisecondsAndPreservesInputFocusInBothThemes() async throws {
        let (window, button, _, _) = try await fixture()
        let responder = window.firstResponder, keyWindow = NSApp.keyWindow
        XCTAssertFalse(button.hoverFeedback.enabled) // Tooltip tracking does not depend on background feedback.
        XCTAssertEqual(button.accessibilityHelp(), button.toolTip)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            window.contentView?.layoutSubtreeIfNeeded()
            hover(button)
            try await Task.sleep(for: .milliseconds(140))
            XCTAssertFalse(tooltip.isVisible)
            try await Task.sleep(for: .milliseconds(240))
            XCTAssertTrue(tooltip.isVisible); XCTAssertEqual(tooltip.displayedText, button.toolTip)
            let delay = try XCTUnwrap(tooltip.presentationDelay)
            XCTAssertGreaterThanOrEqual(delay, 0.3); XCTAssertLessThan(delay, 0.6)
            XCTAssertFalse(tooltip.tooltipWindow?.canBecomeKey ?? true)
            XCTAssertTrue(window.firstResponder === responder); XCTAssertTrue(NSApp.keyWindow === keyWindow)
            print("Tooltip \(name) presentation: \(Int(delay * 1000)) ms")
            try captureTooltip(named: "tooltip-" + name)
            tooltip.dismiss()
        }
    }

    func testConnectionTooltipTextFitsWhenReusingPanelInBothThemes() async throws {
        let (window, button, _, _) = try await fixture()
        let responder = window.firstResponder
        let longHost = Array(repeating: "long-host-name", count: 12).joined(separator: ".") + ".example.test"
        let cases = [
            ("original", "默认 · tester@192.0.2.10:2222"),
            ("favorite", "开发服务器\ntester@server.example.test:22\n目录：默认"),
            ("long-name", String(repeating: "很长的连接名称与说明 ", count: 15) + "\ntester@host.example.test:22\n目录：正式/数据库"),
            ("long-address", "长地址服务器\ntester@\(longHost):2222\n目录：正式/数据库"),
            ("short", "短提示")
        ]
        var reusedPanel: NSWindow?
        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            var heights: [CGFloat] = []
            for (name, text) in cases {
                button.toolTip = text; hover(button); try await waitForTooltip()
                XCTAssertTrue(tooltip.isVisible); XCTAssertEqual(tooltip.displayedText, text)
                let panel = try XCTUnwrap(tooltip.tooltipWindow), content = try XCTUnwrap(panel.contentView)
                content.layoutSubtreeIfNeeded()
                let field = try XCTUnwrap(content.subviews.compactMap { $0 as? NSTextField }.first)
                XCTAssertEqual(field.stringValue, text)
                // Inspect the final control's required drawing area, not just the stored tooltip string.
                let required = try XCTUnwrap(field.cell).cellSize(forBounds:
                    NSRect(x: 0, y: 0, width: field.bounds.width, height: CGFloat.greatestFiniteMagnitude))
                XCTAssertGreaterThanOrEqual(field.bounds.height, ceil(required.height), "\(theme)/\(name): clipped text")
                XCTAssertGreaterThanOrEqual(field.bounds.width, ceil(required.width), "\(theme)/\(name): clipped text")
                XCTAssertTrue(content.bounds.contains(field.frame)); XCTAssertTrue(field.visibleRect.contains(field.bounds))
                XCTAssertTrue(try XCTUnwrap(window.screen).visibleFrame.contains(panel.frame))
                XCTAssertLessThanOrEqual(panel.frame.width, 376)
                XCTAssertTrue(window.firstResponder === responder)
                if let reusedPanel { XCTAssertTrue(panel === reusedPanel) }
                else { reusedPanel = panel }
                heights.append(panel.frame.height)
                try captureTooltip(named: "tooltip-\(name)-\(theme)")
                tooltip.dismiss()
            }
            XCTAssertLessThan(try XCTUnwrap(heights.last), heights[1])
        }
    }

    func testChangingButtonsRestartsDelayAndUsesOnlyOnePanel() async throws {
        let (_, first, second, _) = try await fixture()
        hover(first); try await Task.sleep(for: .milliseconds(180))
        hover(second); try await Task.sleep(for: .milliseconds(180))
        XCTAssertFalse(tooltip.isVisible)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(tooltip.isVisible); XCTAssertEqual(tooltip.displayedText, second.toolTip)
        let panel = tooltip.tooltipWindow
        hover(first); XCTAssertFalse(tooltip.isVisible)
        try await waitForTooltip()
        XCTAssertEqual(tooltip.displayedText, first.toolTip); XCTAssertTrue(tooltip.tooltipWindow === panel)
        first.toolTip = "已更新的说明"
        XCTAssertFalse(tooltip.isVisible); XCTAssertNil(tooltip.owner)
    }

    func testLeaveClickKeyAndScrollCancelPendingAndVisibleTooltips() async throws {
        let (window, first, _, _) = try await fixture()
        hover(first)
        tooltip.pointerLocation = { _ in NSPoint(x: -100, y: -100) }; tooltip.updatePointer(in: window)
        try await waitForTooltip(); XCTAssertFalse(tooltip.isVisible)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point(at: first), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        let scroll = try XCTUnwrap(NSEvent(cgEvent: try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil,
            units: .pixel, wheelCount: 1, wheel1: 10, wheel2: 0, wheel3: 0))))
        for event in [click, key, scroll] {
            hover(first); tooltip.handle(event)
            try await waitForTooltip(); XCTAssertFalse(tooltip.isVisible); XCTAssertNil(tooltip.owner)
            hover(first); try await waitForTooltip(); XCTAssertTrue(tooltip.isVisible)
            tooltip.handle(event); XCTAssertFalse(tooltip.isVisible); XCTAssertNil(tooltip.owner)
        }
    }

    func testHiddenRemovedAndScrolledTargetsDismissImmediately() async throws {
        let (window, first, _, _) = try await fixture()
        hover(first); try await waitForTooltip(); XCTAssertTrue(tooltip.isVisible)
        first.isHidden = true; XCTAssertFalse(tooltip.isVisible)
        first.isHidden = false; hover(first)
        window.contentView?.setBoundsOrigin(NSPoint(x: 0, y: 10))
        XCTAssertNil(tooltip.owner)
        try await waitForTooltip(); XCTAssertFalse(tooltip.isVisible)
        window.contentView?.setBoundsOrigin(.zero)
        hover(first); first.removeFromSuperview()
        XCTAssertNil(tooltip.owner)
        try await waitForTooltip(); XCTAssertFalse(tooltip.isVisible)
    }

    func testPresentationRechecksPointerOcclusionAndWindowEligibility() async throws {
        let (window, first, _, _) = try await fixture()
        hover(first)
        tooltip.pointerLocation = { _ in NSPoint(x: -100, y: -100) } // No tracking event arrives before the deadline.
        try await waitForTooltip(); XCTAssertFalse(tooltip.isVisible)
        hover(first)
        let cover = NSView(frame: first.frame); window.contentView?.addSubview(cover)
        try await waitForTooltip(); XCTAssertFalse(tooltip.isVisible)
        cover.removeFromSuperview(); hover(first); tooltip.canPresent = { _ in false }
        try await waitForTooltip(); XCTAssertFalse(tooltip.isVisible)
    }

    func testLongTooltipSwitchesWindowsAndWindowResignCancelsIt() async throws {
        let (firstWindow, first, _, _) = try await fixture()
        let secondWindow = NSWindow(contentRect: NSRect(x: 650, y: 100, width: 360, height: 220),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        secondWindow.isReleasedWhenClosed = false; defer { secondWindow.close() }
        let second = ActionButton("最近连接") {}
        second.frame = NSRect(x: 20, y: 100, width: 120, height: 30)
        second.toolTip = String(repeating: "很长的连接名称与说明 ", count: 15) + "\ndemo@host.example.invalid:2222"
        secondWindow.contentView?.addSubview(second); secondWindow.orderFront(nil)
        try await Task.sleep(for: .milliseconds(80))
        tooltip.canPresent = { ($0 === firstWindow || $0 === secondWindow) && $0.isVisible }
        hover(first); try await waitForTooltip()
        let panel = tooltip.tooltipWindow
        hover(second); XCTAssertFalse(tooltip.isVisible)
        try await waitForTooltip()
        XCTAssertTrue(tooltip.isVisible); XCTAssertTrue(tooltip.owner === second); XCTAssertTrue(tooltip.tooltipWindow === panel)
        XCTAssertEqual(tooltip.displayedText, second.toolTip)
        let frame = try XCTUnwrap(tooltip.tooltipWindow?.frame), screen = try XCTUnwrap(secondWindow.screen)
        XCTAssertTrue(screen.visibleFrame.contains(frame)); XCTAssertLessThanOrEqual(frame.width, 376)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: secondWindow)
        XCTAssertFalse(tooltip.isVisible); XCTAssertNil(tooltip.owner)
    }

    func testTooltipPlacementFlipsAndClampsToScreenEdges() {
        let screen = NSRect(x: -1000, y: 40, width: 1000, height: 700), size = NSSize(width: 260, height: 60)
        for anchor in [NSRect(x: -990, y: 45, width: 30, height: 24), NSRect(x: -20, y: 700, width: 30, height: 24)] {
            let frame = HoverTooltipController.frame(for: size, anchor: anchor, visibleFrame: screen)
            XCTAssertTrue(screen.insetBy(dx: 4, dy: 4).contains(frame))
            if anchor.minY < 100 { XCTAssertGreaterThan(frame.minY, anchor.maxY) }
            else { XCTAssertLessThan(frame.maxY, anchor.minY) }
        }
    }
}
