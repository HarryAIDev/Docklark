import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class WorkspaceInteractionTests: XCTestCase {
    private func fixture(preferences: WorkspaceViewPreferences? = nil) throws -> SessionWindowController {
        _ = NSApplication.shared
        let name = "Docklark.WorkspaceInteractions." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let colors = TerminalColorSettings(defaults: defaults); colors.configure(store: store)
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            colors: colors, opacity: WindowOpacitySettings(defaults: defaults), viewPreferences: preferences ?? WorkspaceViewPreferences(defaults: defaults))
        workspace.showWindow(nil)
        addTeardownBlock { @MainActor in
            workspace.window?.close(); defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        return workspace
    }
    private func open(_ workspace: SessionWindowController, name: String = "服务器", host: String = "example.invalid") throws -> SSHSession {
        workspace.open(ConnectionProfile(name: name, host: host, username: "offline"), startImmediately: false)
        return try XCTUnwrap(workspace.selected)
    }
    private func settle(_ workspace: SessionWindowController) async throws {
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func click(_ item: NSMenuItem) throws {
        XCTAssertTrue(item.isEnabled); XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func captureFixture(_ workspace: SessionWindowController, name: String) throws {
        guard let evidence = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let window = workspace.window else { return }
        let directory = URL(fileURLWithPath: evidence)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        window.contentView?.layoutSubtreeIfNeeded(); window.contentView?.displayIfNeeded()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory.appendingPathComponent(name + ".png").path]
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }

    func testDuplicateTargetsClickedTabAndCopiesAppearanceWithoutCredentialsOrLock() throws {
        let workspace = try fixture(), a = try open(workspace), b = try open(workspace, name: "另一个")
        a.displayName = "自定义名称"; a.terminal.font = .monospacedSystemFont(ofSize: 19, weight: .regular)
        workspace.setTabColor(0x64B5F6, for: a.id); workspace.toggleTabLock(a.id)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        let button = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == a.id })
        let menu = button.makeContextMenu()
        XCTAssertEqual(workspace.selectedTabID, b.id)
        try click(try XCTUnwrap(menu.item(withTitle: L10n.text("workspace.duplicate_session"))))
        let copy = try XCTUnwrap(workspace.selected)
        XCTAssertNotEqual(copy.id, a.id); XCTAssertFalse(copy === a)
        XCTAssertEqual(copy.profile, a.profile); XCTAssertEqual(copy.displayName, "自定义名称")
        XCTAssertEqual(copy.terminal.font.pointSize, 19); XCTAssertEqual(copy.tabAppearance.color, 0x64B5F6)
        XCTAssertFalse(copy.isLocked); XCTAssertFalse(copy.isRunning)
        XCTAssertEqual(workspace.layout.tabs, [a.id, copy.id, b.id]); XCTAssertTrue(workspace.store.value.connections.isEmpty)
        workspace.closeTabs([a.id, copy.id, b.id])
        XCTAssertEqual(workspace.layout.tabs, [a.id]); XCTAssertFalse(workspace.canCloseTab(a.id))
        workspace.closeSelected(); XCTAssertNotNil(workspace.session(a.id))
    }
    func testDoubleClickOnlyDuplicatesOnceAndCloseButtonStaysSeparate() throws {
        let workspace = try fixture(), a = try open(workspace)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        let button = try XCTUnwrap(pane.tabButtons.first)
        button.activate(clickCount: 2)
        XCTAssertEqual(workspace.sessions.count, 2)
        let current = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == a.id })
        current.activate(clickCount: 3); XCTAssertEqual(workspace.sessions.count, 2)
        current.closeButton.performClick(nil); XCTAssertEqual(workspace.sessions.count, 1)
    }
    func testHomeDuplicateIsUnlockedAndConnectingPreservesOriginalLock() throws {
        let workspace = try fixture(), home = try XCTUnwrap(workspace.selectedTabID)
        workspace.setTabColor(0x81C784, for: home); workspace.toggleTabLock(home)
        let copy = try XCTUnwrap(workspace.duplicateTab(home))
        XCTAssertNotNil(workspace.tab(copy)?.home); XCTAssertFalse(try XCTUnwrap(workspace.tab(copy)).isLocked)
        XCTAssertEqual(workspace.tab(copy)?.appearance.color, 0x81C784)
        workspace.select(home)
        let session = try open(workspace)
        XCTAssertTrue(session.isLocked); XCTAssertEqual(session.tabAppearance.color, 0x81C784)
        session.setTerminalTitle(source: session.terminal, title: "\n\u{1b}")
        XCTAssertEqual(session.tabTitle(showTerminalTitle: true), session.displayName)
    }
    func testPointerTrackingDistinguishesDoubleClickDragAndEscape() async throws {
        let workspace = try fixture(), session = try open(workspace)
        try await settle(workspace)
        let window = try XCTUnwrap(workspace.window), pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        func event(_ type: NSEvent.EventType, point: NSPoint, count: Int = 2) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1))
        }
        var button = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == session.id })
        var point = button.convert(NSPoint(x: 25, y: 14), to: nil)
        NSApp.postEvent(try event(.leftMouseUp, point: point), atStart: true)
        button.mouseDown(with: try event(.leftMouseDown, point: point))
        XCTAssertEqual(workspace.sessions.count, 2)
        try await settle(workspace)
        button = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == session.id })
        point = button.convert(NSPoint(x: 25, y: 14), to: nil)
        let dragged = NSPoint(x: point.x + 10, y: point.y)
        NSApp.postEvent(try event(.leftMouseUp, point: dragged), atStart: true)
        NSApp.postEvent(try event(.leftMouseDragged, point: dragged), atStart: true)
        button.mouseDown(with: try event(.leftMouseDown, point: point))
        XCTAssertEqual(workspace.sessions.count, 2)
        button = try XCTUnwrap(pane.tabButtons.first { $0.sessionID == session.id })
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        NSApp.postEvent(escape, atStart: true); button.mouseDown(with: try event(.leftMouseDown, point: point))
        XCTAssertEqual(workspace.sessions.count, 2)
    }
    func testGlobalVisibilityReclaimsHeightAcrossWindowsAndRestores() async throws {
        let one = try fixture(), two = try fixture(preferences: one.viewPreferences)
        _ = try open(one); _ = try open(two)
        try await settle(one); try await settle(two)
        let first = try XCTUnwrap(one.panes[one.layout.activePane]), second = try XCTUnwrap(two.panes[two.layout.activePane])
        let before = first.terminalContainer.frame.height
        one.focusComposer()
        for row in WorkspaceRow.allCases { one.viewPreferences.setVisible(row, false) }
        try await settle(one); try await settle(two)
        XCTAssertTrue(one.commandToolbarHost.isHidden); XCTAssertTrue(two.commandToolbarHost.isHidden)
        XCTAssertTrue(first.tabBar.isHidden); XCTAssertTrue(second.tabBar.isHidden)
        XCTAssertTrue(one.commandController.view.isHidden); XCTAssertEqual(one.commandController.preferredHeight, 0)
        XCTAssertGreaterThan(first.terminalContainer.frame.height, before + 100)
        XCTAssertFalse(first.resourceMonitor.isCollecting)
        XCTAssertTrue(one.window?.firstResponder === one.selected?.terminal)
        one.focusComposer(); try await settle(one)
        XCTAssertFalse(one.commandController.view.isHidden); XCTAssertFalse(two.commandController.view.isHidden)
        XCTAssertEqual(one.commandController.preferredHeight, 38)
        one.viewPreferences.restoreDefaults(); try await settle(one)
        XCTAssertFalse(first.tabBar.isHidden)
        XCTAssertEqual(one.commandController.preferredHeight + Double(one.commandController.quickCommandsBar.horizontalHeight), 72)
        XCTAssertEqual(first.terminalContainer.frame.height, before, accuracy: 2)
    }
    func testTabDisplayPersistenceIgnoresUnauthenticatedTitleAndAccentAfterMove() async throws {
        let one = try fixture(), a = try open(one), b = try open(one)
        a.setTerminalTitle(source: a.terminal, title: "\u{1B}远端标题\n")
        one.viewPreferences.setShown(.terminalTitle, true)
        XCTAssertEqual(a.tabTitle(showTerminalTitle: true), a.profile.name)
        a.displayName = "人工名称"; XCTAssertEqual(a.tabTitle(showTerminalTitle: true), "人工名称")
        one.setTabColor(0xE57373, for: a.id); one.select(a.id)
        try await settle(one)
        let pane = try XCTUnwrap(one.panes[one.layout.activePane])
        XCTAssertEqual(NSColor(cgColor: try XCTUnwrap(pane.accentStrip.layer?.backgroundColor))?.rgbValue, 0xE57373)
        one.select(b.id); one.setTabColor(0x64B5F6, for: b.id); try await settle(one)
        XCTAssertEqual(NSColor(cgColor: try XCTUnwrap(pane.accentStrip.layer?.backgroundColor))?.rgbValue, 0x64B5F6)
        one.toggleTabLock(a.id)
        let two = try fixture(preferences: one.viewPreferences)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(a.id, from: one, to: two, pane: two.layout.activePane))
        XCTAssertTrue(two.session(a.id) === a); XCTAssertTrue(a.isLocked)
        let target = try XCTUnwrap(two.panes[two.layout.activePane]); try await settle(two)
        XCTAssertEqual(NSColor(cgColor: try XCTUnwrap(target.accentStrip.layer?.backgroundColor))?.rgbValue, 0xE57373)
    }
    func testQuickCommandContextCopiesStableIDAndWheelScrollsOnlyButtons() async throws {
        let workspace = try fixture()
        for index in 1...35 { XCTAssertTrue(workspace.store.upsert(QuickCommand(name: "命令 \(index)", text: "echo \(index)"))) }
        workspace.window?.setContentSize(NSSize(width: 850, height: 600)); try await settle(workspace)
        let controller = workspace.commandController
        let bars = descendants(controller.quickCommandsBar).compactMap { $0 as? HorizontalBar }
        let bar = try XCTUnwrap(bars.first)
        XCTAssertGreaterThan(bar.row.bounds.width, bar.contentView.bounds.width)
        let before = bar.contentView.bounds.minX
        bar.scrollHorizontally(by: 200); XCTAssertGreaterThan(bar.contentView.bounds.minX, before)
        bar.scrollHorizontally(by: 100000); XCTAssertEqual(bar.contentView.bounds.maxX, bar.row.bounds.maxX, accuracy: 1)
        bar.scrollHorizontally(by: -100000); XCTAssertEqual(bar.contentView.bounds.minX, 0)
        let command = try XCTUnwrap(workspace.store.value.commands.first)
        let menu = controller.makeCommandMenu(command.id)
        try click(try XCTUnwrap(menu.item(withTitle: L10n.text("common.duplicate"))))
        let copy = try XCTUnwrap(workspace.store.value.commands.last)
        XCTAssertNotEqual(copy.id, command.id); XCTAssertEqual(copy.text, command.text); XCTAssertEqual(copy.mode, command.mode)
        XCTAssertNotNil(controller.makeCommandMenu(nil).item(withTitle: L10n.text("catalog_store.new_quick_command")))
        XCTAssertEqual(controller.makeCommandMenu(nil).items.count, 3)
    }
    func testQuickCommandScrollReconcilesStationaryPointerAndClearsHoverAnimations() async throws {
        let workspace = try fixture(), session = try open(workspace)
        for index in 0..<35 {
            XCTAssertTrue(workspace.store.upsert(QuickCommand(name: String(format: "命令 %02d", index), text: "echo \(index)")))
        }
        workspace.window?.setContentSize(NSSize(width: 850, height: 600)); try await settle(workspace)
        workspace.focusSelected()
        let bar = workspace.commandController.quickBar
        let buttons = bar.row.arrangedSubviews.compactMap { $0 as? WorkspaceHoverButton }
        let first = try XCTUnwrap(buttons.first)
        let point = first.convert(NSPoint(x: first.bounds.midX, y: first.bounds.midY), to: nil)
        bar.hoverLocation = { _ in point }
        first.mouseEntered(with: NSEvent())
        XCTAssertTrue(first.hoverFeedback.isHovered)
        for index in 1...10 {
            let origin = buttons[index].frame.minX - first.frame.minX
            // Direct clip movement exercises the notification used by native momentum/scroller updates.
            bar.contentView.setBoundsOrigin(NSPoint(x: origin, y: 0))
            XCTAssertTrue(buttons[index].hoverFeedback.isHovered, "button \(index)")
            XCTAssertEqual(buttons.filter { $0.hoverFeedback.isHovered }.count, 1)
            XCTAssertNil(first.layer?.animation(forKey: "Docklark.Hover"))
            XCTAssertEqual(first.layer?.backgroundColor?.alpha ?? 0, 0)
            // Delayed tracking events and tracking-area reconstruction must not revive old owners.
            first.mouseEntered(with: NSEvent()); buttons[index].updateTrackingAreas()
            XCTAssertTrue(buttons[index].hoverFeedback.isHovered)
            XCTAssertEqual(buttons.filter { $0.hoverFeedback.isHovered }.count, 1)
        }
        XCTAssertTrue(workspace.window?.firstResponder === session.terminal)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            workspace.window?.appearance = NSAppearance(named: theme)
            bar.reconcileButtonHover()
            try captureFixture(workspace, name: "quick-command-scroll-\(theme == .aqua ? "light" : "dark")")
        }
        bar.hoverLocation = { _ in NSPoint(x: -100, y: -100) }
        buttons[10].mouseExited(with: NSEvent())
        XCTAssertFalse(buttons.contains { $0.hoverFeedback.isHovered })
    }

    func testQuickCommandHoverRespectsOcclusionReplacementHidingAndRemoval() async throws {
        let workspace = try fixture(); _ = try open(workspace)
        XCTAssertTrue(workspace.store.upsert(QuickCommand(name: "悬停测试", text: "echo hover")))
        try await settle(workspace)
        let controller = workspace.commandController
        let bar = controller.quickBar
        let old = try XCTUnwrap(bar.row.arrangedSubviews.first as? WorkspaceHoverButton)
        let point = old.convert(NSPoint(x: old.bounds.midX, y: old.bounds.midY), to: nil)
        bar.hoverLocation = { _ in point }; bar.reconcileButtonHover()
        XCTAssertTrue(old.hoverFeedback.isHovered)
        let root = try XCTUnwrap(workspace.window?.contentView)
        let cover = NSView(frame: root.convert(old.bounds, from: old)); root.addSubview(cover)
        bar.reconcileButtonHover(); XCTAssertFalse(old.hoverFeedback.isHovered)
        cover.removeFromSuperview(); bar.reconcileButtonHover(); XCTAssertTrue(old.hoverFeedback.isHovered)
        controller.reloadCatalog(); try await settle(workspace)
        XCTAssertFalse(old.hoverFeedback.isHovered); XCTAssertEqual(old.layer?.backgroundColor?.alpha ?? 0, 0)
        let replacement = try XCTUnwrap(bar.row.arrangedSubviews.first as? WorkspaceHoverButton)
        XCTAssertTrue(replacement.hoverFeedback.isHovered)
        controller.quickCommandsBar.isHidden = true
        XCTAssertFalse(replacement.hoverFeedback.isHovered)
        controller.quickCommandsBar.isHidden = false; try await settle(workspace)
        XCTAssertTrue(replacement.hoverFeedback.isHovered)
        bar.removeFromSuperview()
        XCTAssertFalse(replacement.hoverFeedback.isHovered)
        XCTAssertNil(replacement.layer?.animation(forKey: "Docklark.Hover"))
    }
    func testSortAndArrangeRetainSessionsAndActiveSelection() async throws {
        let workspace = try fixture(), a = try open(workspace, name: "主机 10", host: "b.invalid")
        let b = try open(workspace, name: "主机 2", host: "a.invalid"), c = try open(workspace, name: "主机 2", host: "a.invalid")
        let group = workspace.layout.activePane
        workspace.sortTabs(in: group, byHost: false)
        XCTAssertEqual(workspace.layout.tabs, [b.id, c.id, a.id]); XCTAssertEqual(workspace.selectedTabID, c.id)
        try await settle(workspace)
        workspace.splitTab(a.id, edge: .right); try await settle(workspace)
        let groups = workspace.layout.panes
        workspace.arrange(.rows); try await settle(workspace)
        XCTAssertEqual(workspace.layout.panes, groups)
        workspace.arrange(.merged); XCTAssertEqual(workspace.layout.panes.count, 1)
        for session in [a, b, c] { XCTAssertTrue(workspace.session(session.id) === session) }
    }
    func testVerticalAndNestedSplitFillWorkspaceAndKeepComposerAtBottom() async throws {
        let workspace = try fixture(), a = try open(workspace), b = try open(workspace, name: "第二个")
        workspace.setTabColor(0x64B5F6, for: a.id); workspace.setTabColor(0x4DD0E1, for: b.id)
        for session in [a, b] {
            session.terminal.feed(text: "Docklark - OFFLINE LAYOUT TEST\r\n\r\ndemo@Precision-Tower-3620:~# \r\n")
        }
        try await settle(workspace)
        workspace.splitTab(a.id, edge: .bottom); try await settle(workspace)
        let root = try XCTUnwrap(workspace.window?.contentView)
        let split = try XCTUnwrap(descendants(workspace.layoutContainer).compactMap { $0 as? NSSplitView }.first)
        let layoutFrame = workspace.layoutContainer.convert(workspace.layoutContainer.bounds, to: root)
        let composer = workspace.commandController.view
        let composerFrame = composer.convert(composer.bounds, to: root)
        let bottom = try XCTUnwrap(workspace.panes.values.first { $0.view.isDescendant(of: split.arrangedSubviews[1]) })
        let monitorFrame = bottom.monitorBar.convert(bottom.monitorBar.bounds, to: root)
        let height = split.arrangedSubviews[1].frame.height
        try captureFixture(workspace, name: "split-before")
        split.setPosition(split.arrangedSubviews[0].frame.height - 90, ofDividerAt: 0)
        try await settle(workspace)
        XCTAssertEqual(workspace.layoutContainer.convert(workspace.layoutContainer.bounds, to: root), layoutFrame)
        XCTAssertEqual(composer.convert(composer.bounds, to: root), composerFrame)
        XCTAssertEqual(bottom.monitorBar.convert(bottom.monitorBar.bounds, to: root), monitorFrame)
        XCTAssertEqual(split.arrangedSubviews[1].frame.height, height + 90, accuracy: 1)
        try captureFixture(workspace, name: "split-after-up")
        for pane in workspace.panes.values {
            let tab = try XCTUnwrap(pane.tabButtons.first)
            let rect = tab.convert(tab.bounds, to: pane.view)
            let accent = pane.accentStrip.convert(pane.accentStrip.bounds, to: pane.view)
            XCTAssertEqual(rect.minY, accent.maxY, accuracy: 1)
            XCTAssertEqual(pane.tabBar.bounds.height, 30, accuracy: 0.1)
        }
        let c = try open(workspace, name: "嵌套面板")
        workspace.splitTab(c.id, edge: .right); try await settle(workspace)
        for nested in descendants(workspace.layoutContainer).compactMap({ $0 as? NSSplitView }) {
            let available = (nested.isVertical ? nested.bounds.width : nested.bounds.height) - nested.dividerThickness
            nested.setPosition(available * 0.4, ofDividerAt: 0)
        }
        try await settle(workspace)
        XCTAssertEqual(composer.convert(composer.bounds, to: root), composerFrame)
        XCTAssertEqual(workspace.layoutContainer.convert(workspace.layoutContainer.bounds, to: root), layoutFrame)
        try captureFixture(workspace, name: "split-nested")
    }

    func testFontSymbolsAndBottomHoverPreserveActionsAndFocus() async throws {
        let workspace = try fixture(), session = try open(workspace)
        workspace.setTabColor(0x4DD0E1, for: session.id)
        session.terminal.feed(text: "Docklark - OFFLINE HOVER TEST\r\n\r\ndemo@Precision-Tower-3620:~# ")
        XCTAssertTrue(workspace.store.upsert(QuickCommand(name: "悬停测试", text: "echo hover")))
        workspace.commandController.reloadCatalog()
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(), store: workspace.store,
            windows: { [weak workspace] in [workspace].compactMap { $0 } }, newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        workspace.installCommandToolbar(menus: menus); try await settle(workspace); workspace.focusSelected()
        let toolbar = try XCTUnwrap(workspace.commandToolbar)
        for command in [WorkspaceMenuCommand.smallerFont, .largerFont, .defaultFont] {
            let button = try XCTUnwrap(descendants(toolbar).compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "Docklark.Toolbar." + command.rawValue
            })
            XCTAssertEqual(button.image?.locale?.language.languageCode?.identifier, "en")
            XCTAssertTrue(button.toolTip?.hasPrefix(command.title) == true)
        }
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        let controls = descendants(workspace.commandController.view) + descendants(pane.monitorBar)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            workspace.window?.appearance = NSAppearance(named: theme)
            for button in controls.compactMap({ $0 as? WorkspaceHoverButton }) {
                XCTAssertTrue(button.hoverFeedback.enabled)
                let target = button.target, action = button.action, enabled = button.isEnabled
                button.hoverFeedback.setHovered(true)
                XCTAssertTrue(workspace.window?.firstResponder === session.terminal)
                XCTAssertTrue(button.target === target); XCTAssertEqual(button.action, action)
                button.isEnabled = false; XCTAssertEqual(button.layer?.backgroundColor?.alpha ?? 0, 0)
                button.isEnabled = enabled; button.hoverFeedback.setHovered(false)
                XCTAssertEqual(button.layer?.backgroundColor?.alpha ?? 0, 0)
            }
            for picker in controls.compactMap({ $0 as? WorkspaceHoverPopUpButton }) {
                let selected = picker.indexOfSelectedItem
                picker.hoverFeedback.setHovered(true)
                XCTAssertEqual(picker.indexOfSelectedItem, selected)
                XCTAssertTrue(workspace.window?.firstResponder === session.terminal)
                picker.hoverFeedback.setHovered(false)
            }
            if let button = controls.compactMap({ $0 as? ActionButton }).first(where: { $0.title == "悬停测试" }),
               let reference = descendants(toolbar).compactMap({ $0 as? WorkspaceToolbarButton }).first(where: {
                   $0.identifier?.rawValue == "Docklark.Toolbar." + WorkspaceMenuCommand.defaultFont.rawValue
               }) {
                let enabled = reference.isEnabled
                reference.isEnabled = true // Show the existing toolbar hover style in the offline fixture.
                button.mouseEntered(with: NSEvent()); reference.mouseEntered(with: NSEvent())
                pane.monitorBar.detailsButton.mouseEntered(with: NSEvent())
                workspace.commandController.scopePicker.mouseEntered(with: NSEvent())
                try await Task.sleep(for: .milliseconds(160))
                try captureFixture(workspace, name: "hover-\(theme == .aqua ? "light" : "dark")")
                button.mouseExited(with: NSEvent()); reference.mouseExited(with: NSEvent())
                reference.isEnabled = enabled
                pane.monitorBar.detailsButton.mouseExited(with: NSEvent())
                workspace.commandController.scopePicker.mouseExited(with: NSEvent())
            }
        }
    }
    func testDividerGestureYieldsToOutputAndEscapeRestoresItsStart() async throws {
        let workspace = try fixture(), a = try open(workspace), _ = try open(workspace, name: "第二个")
        try await settle(workspace); workspace.splitTab(a.id, edge: .right); try await settle(workspace)
        let split = try XCTUnwrap(descendants(workspace.layoutContainer).compactMap { $0 as? NSSplitView }.first)
        let handle = try XCTUnwrap(descendants(split).compactMap { $0 as? SplitDividerHandle }.first)
        let window = try XCTUnwrap(workspace.window)
        func mouse(_ type: NSEvent.EventType, _ point: NSPoint, count: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1))
        }
        let start = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let original = split.arrangedSubviews[0].frame.width
        let target = NSPoint(x: start.x - 100, y: start.y)
        handle.mouseDown(with: try mouse(.leftMouseDown, start))
        // Reaching this line proves mouseDown did not enter a nested tracking loop.
        a.terminal.feed(text: "output-during-drag\r\n")
        handle.mouseDragged(with: try mouse(.leftMouseDragged, target)); try await settle(workspace)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, original - 100, accuracy: 1)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: target, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        handle.keyDown(with: escape); try await settle(workspace)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, original, accuracy: 1)
        XCTAssertTrue(String(decoding: a.terminal.getBufferAsData(), as: UTF8.self).contains("output-during-drag"))
        handle.mouseDown(with: try mouse(.leftMouseDown, start))
        handle.mouseDragged(with: try mouse(.leftMouseDragged, target))
        handle.mouseUp(with: try mouse(.leftMouseUp, target))
        let final = a.terminal.terminalDimensions
        try await settle(workspace)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, original - 100, accuracy: 1)
        XCTAssertEqual(a.terminal.terminalDimensions.cols, final.cols)
        XCTAssertEqual(a.terminal.terminalDimensions.rows, final.rows)
        let changedWidth = split.arrangedSubviews[0].frame.width
        handle.mouseDown(with: try mouse(.leftMouseDown, target))
        handle.mouseDragged(with: try mouse(.leftMouseDragged, start))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try await settle(workspace)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, changedWidth, accuracy: 1)
        handle.mouseDown(with: try mouse(.leftMouseDown, target, count: 2)); try await settle(workspace)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, (split.bounds.width - split.dividerThickness) / 2, accuracy: 1)
    }

    func testConnectedSelectedTabColorsAndScrollingScreenshots() async throws {
        let workspace = try fixture()
        var sessions: [SSHSession] = []
        for index in 1...8 { sessions.append(try open(workspace, name: "SSH 服务器 \(index)")) }
        let selected = sessions[5]; workspace.select(selected.id)
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        workspace.window?.setContentSize(NSSize(width: 850, height: 600)); try await settle(workspace)
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            workspace.window?.appearance = NSAppearance(named: theme)
            for color: UInt32? in [nil, 0x64B5F6] {
                workspace.setTabColor(color, for: selected.id); try await settle(workspace)
                pane.tabBar.scrollHorizontally(by: 200); try await settle(workspace)
                if ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] != nil {
                    try await Task.sleep(for: .milliseconds(1600)) // Let the native overlay scroller fade.
                }
                let button = try XCTUnwrap(pane.tabButtons.first(where: \.selected))
                XCTAssertEqual(NSColor(cgColor: try XCTUnwrap(pane.accentStrip.layer?.backgroundColor))?.rgbValue, button.fillColor.rgbValue)
                XCTAssertTrue(pane.tabBar.row is SessionTabRow)
                try captureFixture(workspace, name: "connected-tab-\(theme == .aqua ? "light" : "dark")-\(color == nil ? "default" : "blue")")
            }
        }
        workspace.select(sessions[0].id); workspace.setTabColor(0x64B5F6, for: sessions[0].id)
        try await settle(workspace); pane.tabBar.scrollHorizontally(by: -100000); pane.tabBar.scrollHorizontally(by: 30)
        if ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] != nil { try await Task.sleep(for: .milliseconds(1600)) }
        try await settle(workspace); try captureFixture(workspace, name: "connected-tab-clipped")
    }

    func testPreferencesRoundTripAndHoverPreserveResponder() throws {
        let name = "Docklark.PreferenceRoundTrip." + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = WorkspaceViewPreferences(defaults: defaults)
        preferences.setVisible(.favorites, false); preferences.setShown(.numbers, false); preferences.setShown(.terminalTitle, true)
        let restored = WorkspaceViewPreferences(defaults: defaults)
        XCTAssertFalse(restored.isVisible(.favorites)); XCTAssertFalse(restored.shows(.numbers)); XCTAssertTrue(restored.shows(.terminalTitle))
        let workspace = try fixture(), session = try open(workspace)
        workspace.focusSelected()
        let button = WorkspaceToolbarButton(frame: NSRect(x: 0, y: 0, width: 28, height: 26))
        workspace.window?.contentView?.addSubview(button)
        button.hoverFeedback.setHovered(true)
        XCTAssertTrue(button.hoverFeedback.isHovered); XCTAssertTrue(workspace.window?.firstResponder === session.terminal)
        button.isEnabled = false
        XCTAssertEqual(button.layer?.backgroundColor?.alpha, 0)
    }
    func testWorkspaceScreenshotsAndSystemCloseLock() async throws {
        let workspace = try fixture()
        for (index, name) in ["开发服务器", "编译机", "日志中心"].enumerated() {
            var profile = ConnectionProfile(name: name, host: "server-\(index).example.test", username: "demo", tabColorRGB: [0xFFB74D, 0x81C784, 0x64B5F6][index])
            profile.favorite = true; XCTAssertTrue(workspace.store.upsert(profile))
            workspace.open(profile, startImmediately: false)
            workspace.selected?.terminal.feed(text: "Docklark · OFFLINE UI TEST\r\n\r\n\u{1b}[32mdemo@server-\(index)\u{1b}[0m:~$ \r\n")
        }
        for (index, name) in ["设备", "日志", "SN", "VNC", "磁盘", "进程", "SSH", "网络", "负载", "内存", "服务", "配置", "版本", "目录", "容器", "编译", "状态", "时间", "用户", "清理"].enumerated() {
            XCTAssertTrue(workspace.store.upsert(QuickCommand(name: name, text: "echo preview-\(index)")))
        }
        let menus = WorkspaceMenuController(appearance: AppearanceSettings(), store: workspace.store,
            windows: { [weak workspace] in [workspace].compactMap { $0 } }, newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        menus.keyWindow = { [weak workspace] in workspace?.window }
        workspace.installCommandToolbar(menus: menus)
        let selected = try XCTUnwrap(workspace.selectedTabID)
        workspace.toggleTabLock(selected)
        let menu = menus.makeMenu(.tabs, scope: WorkspaceMenuScope(system: true))
        let close = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "Docklark.Command.closeTab" })
        XCTAssertFalse(menus.validateMenuItem(close))
        menus.performCommand(close); XCTAssertEqual(workspace.selectedTabID, selected)
        workspace.toggleTabLock(selected)
        guard let evidence = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: evidence); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            workspace.window?.appearance = NSAppearance(named: appearance)
            for width in [1280.0, 850] {
                workspace.window?.setContentSize(NSSize(width: width, height: 650)); try await settle(workspace)
                let window = try XCTUnwrap(workspace.window)
                let bar = try XCTUnwrap(workspace.panes[workspace.layout.activePane]?.monitorBar)
                var presentation = ResourceMonitorPresentation()
                presentation.sample = try RemoteMetricsSample.parse(Data("""
                DOCKLARK_METRICS_V1
                host offline-preview
                cpu 100 0 0 900 0 0 0 0
                btime 1700000000
                MemTotal: 41125151 kB
                MemAvailable: 36280443 kB
                SwapTotal: 41869640 kB
                SwapFree: 40949269 kB
                load 0.65 0.36 0.14
                uptime 35946000
                cores 8
                DOCKLARK_METRICS_END
                """.utf8))
                presentation.cpuPercent = 8.7; presentation.updatedAt = Date(); presentation.message = "OFFLINE UI TEST"
                bar.update(presentation, endpoint: workspace.selected?.endpointLabel)
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
                // Native buttons/terminal surfaces are compositor-backed; cacheDisplay
                // omits those layers. Capture only this disposable fixture window.
                let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l", String(window.windowNumber),
                    directory.appendingPathComponent("workspace-\(L10n.language.rawValue)-\(theme)-\(Int(width)).png").path]
                try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
            }
        }
    }
}
