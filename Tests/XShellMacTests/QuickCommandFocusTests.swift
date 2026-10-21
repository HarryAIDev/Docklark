import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class QuickCommandFocusTests: XCTestCase {
    private func fixture() throws -> TerminalFixture {
        let fixture = try TerminalFixture()
        addTeardownBlock { await fixture.cleanup() }
        return fixture
    }
    private func workspace(_ fixtures: [TerminalFixture] = []) throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-quick-focus-\(UUID())")
        let suite = "Docklark.QuickFocus.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let workspace = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false,
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        addTeardownBlock { @MainActor in
            workspace.commandController.approveDelivery = nil
            workspace.window?.close(); defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        for fixture in fixtures {
            var layout = workspace.layout; layout.insert(fixture.session.id, in: layout.activePane)
            workspace.applyMovedLayout(layout, receiving: .ssh(fixture.session))
        }
        workspace.commandController.reportMessage = { title, detail in XCTFail("Unexpected command rejection: \(title): \(detail)") }
        workspace.showWindow(nil); workspace.window?.setContentSize(NSSize(width: 1280, height: 820))
        workspace.window?.contentView?.layoutSubtreeIfNeeded()
        return workspace
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func button(_ command: QuickCommand, in workspace: SessionWindowController) throws -> ActionButton {
        XCTAssertTrue(workspace.store.upsert(command)); workspace.commandController.reloadCatalog()
        let title = (command.dangerous ? "⚠ " : "") + command.name
        let button = try XCTUnwrap(descendants(workspace.commandController.view).compactMap { $0 as? ActionButton }.first { $0.title == title })
        XCTAssertFalse(button.acceptsFirstResponder)
        return button
    }
    @discardableResult
    private func click(_ command: QuickCommand, in workspace: SessionWindowController) throws -> ActionButton {
        let button = try button(command, in: workspace)
        button.performClick(nil)
        return button
    }
    private func mouseClick(_ button: ActionButton) throws {
        let window = try XCTUnwrap(button.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        button.mouseDown(with: try event(.leftMouseDown))
    }
    private func exists(_ name: String, in fixture: TerminalFixture) -> Bool {
        FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(name).path)
    }
    private func read(_ name: String, in fixture: TerminalFixture) throws -> Data {
        try Data(contentsOf: fixture.directory.appendingPathComponent(name))
    }

    func testTerminalSendModesWriteExactBytesAndKeepFocus() async throws {
        let f = try fixture(), workspace = try workspace([f])
        try await f.local()
        for mode in [CommandMode.send, .execute] {
            let suffix = mode.rawValue
            f.type("stty raw -echo; printf READY > ready-\(suffix); dd bs=1 count=4 of=input-\(suffix) 2>/dev/null; stty sane; printf DONE > done-\(suffix)\r")
            try await f.wait { self.exists("ready-\(suffix)", in: f) }
            workspace.window?.makeFirstResponder(f.session.terminal)
            try click(QuickCommand(name: "bytes-\(suffix)", text: "ABC", mode: mode), in: workspace)
            XCTAssertTrue(workspace.window?.firstResponder === f.session.terminal)
            if mode == .send {
                try await f.wait { (try? self.read("input-\(suffix)", in: f).count) == 3 }
                XCTAssertFalse(exists("done-\(suffix)", in: f))
                f.type("!")
            }
            try await f.wait { self.exists("done-\(suffix)", in: f) }
            XCTAssertEqual(try read("input-\(suffix)", in: f), Data(Array("ABC".utf8) + [mode == .execute ? 13 : 33]))
            // Wait for zsh to restore ZLE before starting the next raw reader.
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func testTerminalClickUsesActualFocusedSplitDespiteBroadcastAndOtherWindow() async throws {
        let a = try fixture(), b = try fixture(), c = try fixture()
        let first = try workspace([a, b]), second = try workspace([c])
        for f in [a, b, c] { try await f.local() }
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.session.id, from: first, to: first, pane: first.layout.activePane, edge: .right))
        first.window?.contentView?.layoutSubtreeIfNeeded()
        let controller = first.commandController
        controller.workspaceProvider = { [weak first, weak second] in [first, second].compactMap { $0 } }
        controller.setSelectedSessions([a.session.id, b.session.id, c.session.id]); controller.setScope(.selectedSessions)
        XCTAssertEqual(controller.currentPlan()?.recipients.count, 3)
        first.select(b.session.id)
        XCTAssertTrue(first.window!.makeFirstResponder(a.session.terminal))
        XCTAssertEqual(first.selected?.id, b.session.id)
        try click(QuickCommand(name: "focused-split", text: "printf ONLY > focused-only", mode: .execute), in: first)
        try await a.wait { self.exists("focused-only", in: a) }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(exists("focused-only", in: b)); XCTAssertFalse(exists("focused-only", in: c))
        XCTAssertTrue(first.window?.firstResponder === a.session.terminal)
        XCTAssertEqual(controller.currentPlan()?.recipients.count, 3)
        XCTAssertFalse(controller.hasTemporaryScope)
    }

    func testEveryModeStagesInComposerAndOnlySubmitUsesBroadcastScope() async throws {
        let a = try fixture(), b = try fixture(), workspace = try workspace([a, b])
        try await a.local(); try await b.local()
        let controller = workspace.commandController
        controller.workspaceProvider = { [weak workspace] in [workspace].compactMap { $0 } }
        controller.setSelectedSessions([a.session.id, b.session.id]); controller.setScope(.selectedSessions)
        for mode in CommandMode.allCases {
            workspace.focusComposer()
            controller.composer.insertText("old-draft", replacementRange: NSRange(location: NSNotFound, length: 0))
            controller.composer.breakUndoCoalescing()
            XCTAssertTrue(controller.composer.undoManager!.canUndo)
            let command = QuickCommand(name: "composer-\(mode.rawValue)", text: "printf OK > composer-\(mode.rawValue)", mode: mode)
            try click(command, in: workspace)
            XCTAssertEqual(controller.composer.string, command.text)
            XCTAssertFalse(controller.composer.undoManager!.canUndo)
            XCTAssertTrue(workspace.window?.firstResponder === controller.composer)
            try await Task.sleep(for: .milliseconds(100))
            for f in [a, b] { XCTAssertFalse(exists("composer-\(mode.rawValue)", in: f)) }
            controller.sendComposer()
            for f in [a, b] { try await f.wait { self.exists("composer-\(mode.rawValue)", in: f) } }
            XCTAssertTrue(controller.composer.string.isEmpty)
            XCTAssertTrue(workspace.window?.firstResponder === controller.composer)
        }
    }

    func testPreviewPinsTerminalAndComposerReplacementRetainsTemporaryTarget() async throws {
        let a = try fixture(), b = try fixture(), workspace = try workspace([a, b])
        try await a.local(); try await b.local()
        let controller = workspace.commandController
        controller.setSelectedSessions([a.session.id, b.session.id]); controller.setScope(.selectedSessions)
        workspace.select(a.session.id); workspace.viewPreferences.setVisible(.composer, false)
        try click(QuickCommand(name: "pinned-preview", text: "printf PREVIEW > preview", mode: .preview), in: workspace)
        XCTAssertTrue(controller.hasTemporaryScope); XCTAssertTrue(workspace.viewPreferences.isVisible(.composer))
        XCTAssertEqual(controller.currentPlan()?.recipients.map(\.sessionID), [a.session.id])
        workspace.select(b.session.id); workspace.focusComposer()
        try click(QuickCommand(name: "replacement", text: "printf PINNED > replacement", mode: .execute), in: workspace)
        XCTAssertEqual(controller.currentPlan()?.recipients.map(\.sessionID), [a.session.id])
        controller.sendComposer()
        try await a.wait { self.exists("replacement", in: a) }
        XCTAssertFalse(exists("replacement", in: b)); XCTAssertFalse(exists("preview", in: a))
        XCTAssertFalse(controller.hasTemporaryScope)
        XCTAssertEqual(Set(controller.currentPlan()!.recipients.map(\.sessionID)), [a.session.id, b.session.id])
    }

    func testMissingFocusAndUnavailableTerminalStillAllowDraftsWithoutSending() throws {
        let f = try fixture(), workspace = try workspace([f]), controller = workspace.commandController
        XCTAssertFalse(f.session.canAcceptInput)
        workspace.window?.makeFirstResponder(f.session.terminal)
        try click(QuickCommand(name: "offline-preview", text: "echo preview", mode: .preview), in: workspace)
        XCTAssertEqual(controller.composer.string, "echo preview"); XCTAssertFalse(controller.currentPlan()!.canSend)
        controller.cancelTemporaryCommand()
        for mode in CommandMode.allCases {
            workspace.window?.makeFirstResponder(nil)
            try click(QuickCommand(name: "fallback-\(mode.rawValue)", text: "echo fallback", mode: mode), in: workspace)
            XCTAssertEqual(controller.composer.string, "echo fallback")
            XCTAssertTrue(workspace.window?.firstResponder === controller.composer)
            XCTAssertFalse(controller.currentPlan()!.canSend)
        }
        var rejected = 0; controller.reportMessage = { _, _ in rejected += 1 }
        controller.sendComposer()
        XCTAssertEqual(rejected, 1); XCTAssertEqual(controller.composer.string, "echo fallback")
    }

    func testDangerousCommandConfirmsOnlyAtDeliveryAndCancelKeepsDraft() async throws {
        let f = try fixture(), workspace = try workspace([f]), controller = workspace.commandController
        try await f.local(); workspace.focusComposer()
        var approvals = 0, approve = false
        controller.approveDelivery = { _, _ in approvals += 1; return approve }
        let command = QuickCommand(name: "dangerous", text: "printf OK > dangerous", mode: .execute, dangerous: true)
        try click(command, in: workspace)
        XCTAssertEqual(approvals, 0)
        controller.sendComposer()
        XCTAssertEqual(approvals, 1); XCTAssertEqual(controller.composer.string, command.text)
        XCTAssertFalse(exists("dangerous", in: f))
        approve = true; controller.sendComposer()
        try await f.wait { self.exists("dangerous", in: f) }
        XCTAssertEqual(approvals, 2); XCTAssertTrue(controller.composer.string.isEmpty)
        workspace.focusSelected(); approve = false
        try click(QuickCommand(name: "cancel-direct", text: "printf BAD > cancelled", mode: .execute, dangerous: true), in: workspace)
        XCTAssertEqual(approvals, 3); XCTAssertFalse(exists("cancelled", in: f))
    }

    func testConfirmationRejectsRefocusReconnectCloseAndCrossWindowMove() async throws {
        for change in ["focus", "reconnect", "close", "move"] {
            let a = try fixture(), b = try fixture(), first = try workspace([a, b]), second = try workspace()
            try await a.local(); try await b.local(); first.select(a.session.id)
            let controller = first.commandController
            var rejections = 0
            controller.reportMessage = { _, _ in rejections += 1 }
            controller.approveDelivery = { _, _ in
                switch change {
                case "focus": first.select(b.session.id)
                case "reconnect": a.session.reconnect()
                case "close": a.session.close()
                default: XCTAssertTrue(SessionMoveCoordinator.shared.move(a.session.id, from: first, to: second, pane: second.layout.activePane))
                }
                return true
            }
            try click(QuickCommand(name: "stale-\(change)", text: "printf BAD > stale", mode: .execute, dangerous: true), in: first)
            XCTAssertEqual(rejections, 1, change)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(exists("stale", in: a)); XCTAssertFalse(exists("stale", in: b))
        }
    }

    func testPreparedMouseInvocationRejectsReconnectedGeneration() async throws {
        let f = try fixture(), workspace = try workspace([f]), controller = workspace.commandController
        try await f.local(); workspace.focusSelected()
        let generation = f.session.inputGeneration
        let action = controller.prepareQuickCommand(QuickCommand(name: "stale-click", text: "printf BAD > old-generation", mode: .execute))
        f.session.reconnect()
        try await f.wait { f.session.state == .local && f.session.inputGeneration != generation }
        workspace.focusSelected()
        XCTAssertTrue(f.session.canAcceptInput)
        var rejected = 0; controller.reportMessage = { _, _ in rejected += 1 }
        action()
        XCTAssertEqual(rejected, 1)
        XCTAssertFalse(try f.session.sendInteractiveInput("echo stale", execute: true, expectedGeneration: generation))
        XCTAssertFalse(exists("old-generation", in: f))
    }

    func testMouseClickKeepsInputFocusAndRejectsFocusChangeDuringTracking() async throws {
        let f = try fixture(), workspace = try workspace([f]), controller = workspace.commandController
        try await f.local(); workspace.focusSelected()
        let command = QuickCommand(name: "mouse", text: "printf MOUSE > mouse", mode: .execute)
        let button = try button(command, in: workspace)
        try mouseClick(button)
        try await f.wait { self.exists("mouse", in: f) }
        XCTAssertTrue(workspace.window?.firstResponder === f.session.terminal)
        workspace.focusComposer(); try mouseClick(button)
        XCTAssertEqual(controller.composer.string, command.text)
        XCTAssertTrue(workspace.window?.firstResponder === controller.composer)
        controller.cancelTemporaryCommand(); workspace.focusSelected()
        var rejected = 0; controller.reportMessage = { _, _ in rejected += 1 }
        let prepare = try XCTUnwrap(button.prepareInvocation)
        button.prepareInvocation = {
            let action = prepare()
            // Model another main-loop event changing focus after mouse-down captured its target.
            workspace.focusComposer()
            return action
        }
        try mouseClick(button)
        XCTAssertEqual(rejected, 1); XCTAssertTrue(controller.composer.string.isEmpty)
        XCTAssertTrue(workspace.window?.firstResponder === controller.composer)
        button.prepareInvocation = prepare
    }

    func testManualSSHConnectingAcceptsFocusedInputButComposerRemainsBlocked() async throws {
        let f = try fixture(), workspace = try workspace([f]), controller = workspace.commandController
        try await f.local()
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        // A disposable known_hosts file produces a real, interactive pre-authentication prompt.
        f.type(f.connectCommand(port: port).replacingOccurrences(of: "StrictHostKeyChecking=no", with: "StrictHostKeyChecking=ask"))
        try await f.wait { f.session.state == .connecting && f.output.contains("(yes/no") }
        XCTAssertTrue(f.session.canAcceptInput); XCTAssertFalse(f.session.canSendCommands)
        workspace.focusSelected()
        try click(QuickCommand(name: "auth-preview", text: "yes", mode: .preview), in: workspace)
        XCTAssertEqual(controller.composer.string, "yes"); XCTAssertFalse(controller.currentPlan()!.canSend)
        try click(QuickCommand(name: "auth-draft", text: "yes", mode: .execute), in: workspace)
        var rejected = 0; controller.reportMessage = { _, _ in rejected += 1 }
        controller.sendComposer()
        XCTAssertEqual(rejected, 1); XCTAssertEqual(f.session.state, .connecting)
        XCTAssertEqual(controller.composer.string, "yes")
        workspace.focusSelected()
        try click(QuickCommand(name: "auth-without-return", text: "ye", mode: .send), in: workspace)
        try await Task.sleep(for: .milliseconds(100)); XCTAssertEqual(f.session.state, .connecting)
        try click(QuickCommand(name: "auth-with-return", text: "s", mode: .execute), in: workspace)
        try await f.wait { f.session.state == .connected }
        XCTAssertEqual(rejected, 1)
        XCTAssertTrue(workspace.window?.firstResponder === f.session.terminal)
        XCTAssertEqual(controller.composer.string, "yes")
        f.type("printf AUTHENTICATED > \(SessionBridge.shellQuote(f.directory.appendingPathComponent("authenticated").path))\r")
        try await f.wait { self.exists("authenticated", in: f) }
    }

    func testTransferStillRejectsFocusedQuickInput() async throws {
        let f = try fixture(), workspace = try workspace([f]), controller = workspace.commandController
        try await f.local()
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        let header = ZCodec.header(ZHeader(.rqinit)).map { String(format: "\\%03o", $0) }.joined()
        f.type("stty raw -echo; printf '\(header)'; sleep 10\r")
        try await f.wait { f.session.isTransferring }
        workspace.focusSelected()
        var rejected = 0; controller.reportMessage = { _, _ in rejected += 1 }
        try click(QuickCommand(name: "busy", text: "must-not-enter-transfer", mode: .execute), in: workspace)
        XCTAssertEqual(rejected, 1); XCTAssertTrue(f.session.isTransferring)
        XCTAssertFalse(try f.session.sendInteractiveInput("must-not-enter-transfer", execute: true, expectedGeneration: f.session.inputGeneration))
    }
}
