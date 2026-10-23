#if os(macOS)
import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ComposerRoutingRegressionTests: XCTestCase {
    private func workspace() throws -> (SessionWindowController, URL) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-composer-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let defaultsName = "Docklark.Composer." + UUID().uuidString
        let defaults = UserDefaults(suiteName: defaultsName)!
        let window = SessionWindowController(store: store, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), showsStartPage: false,
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        addTeardownBlock { @MainActor in
            let sessions = window.sessions
            for session in sessions { session.close() }
            for _ in 0..<150 where sessions.contains(where: \.isRunning) {
                try? await Task.sleep(for: .milliseconds(20))
            }
            window.window?.close()
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        window.showWindow(nil)
        return (window, directory)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testScopePickerIsLeftOfInputAndSeparateFromQuickCommands() throws {
        let (window, _) = try workspace(), controller = window.commandController
        let views = descendants(controller.view) + descendants(controller.quickCommandsBar)
        let input = try XCTUnwrap(views.first { $0.identifier?.rawValue == "Docklark.ComposerInputRow" } as? NSStackView)
        let tools = try XCTUnwrap(views.first { $0.identifier?.rawValue == "Docklark.QuickCommandRow" } as? NSStackView)
        let scroll = try XCTUnwrap(controller.composer.enclosingScrollView)
        XCTAssertFalse(tools.arrangedSubviews.contains { $0 === controller.scopePicker || $0 === controller.targetButton })
        XCTAssertTrue(input.arrangedSubviews.first === controller.scopePicker)
        XCTAssertTrue(controller.targetButton.isHidden)
        for width in [800.0, 1280.0] {
            window.window?.setContentSize(NSSize(width: width, height: 820))
            for scope in [CommandSendScope.activeSession, .selectedSessions, .allWindows] {
                controller.setScope(scope)
                window.window?.contentView?.layoutSubtreeIfNeeded()
                XCTAssertEqual(controller.targetButton.isHidden, scope != .selectedSessions)
                let pickerFrame = controller.scopePicker.convert(controller.scopePicker.bounds, to: controller.view)
                let inputFrame = scroll.convert(scroll.bounds, to: controller.view)
                XCTAssertLessThan(pickerFrame.maxX, inputFrame.minX)
                XCTAssertEqual(pickerFrame.midY, inputFrame.midY, accuracy: 1)
                XCTAssertGreaterThan(inputFrame.width, 100)
                XCTAssertGreaterThan(tools.convert(tools.bounds, to: controller.view).minY, inputFrame.maxY)
            }
        }
    }

    func testOrdinaryMultiSessionSendDoesNotConfirmAndDangerousCommandStillDoes() async throws {
        let (window, directory) = try workspace()
        let binary = Bundle(for: ComposerRoutingRegressionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("XShellMac")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw ConfigurationError("Build XShellMac before composer PTY tests: \(binary.path)")
        }
        var sessions: [SSHSession] = []
        var homes: [URL] = []
        for name in ["A", "B"] {
            let home = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try "PROMPT='DOCKLARK_COMPOSER_READY> '\nHISTFILE=''\n".write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
            let session = try SSHSession(profile: ConnectionProfile(name: name, host: "127.0.0.1", port: 1, username: NSUserName()),
                helperExecutable: binary.path, environment: ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color"])
            var layout = window.layout; layout.insert(session.id, in: layout.activePane)
            window.applyMovedLayout(layout, receiving: .ssh(session))
            session.startLocalShell(); sessions.append(session); homes.append(home)
        }
        try await wait {
            sessions.allSatisfy { $0.canSendCommands && String(decoding: $0.terminal.getBufferAsData(), as: UTF8.self).contains("DOCKLARK_COMPOSER_READY>") }
        }
        let controller = window.commandController
        controller.workspaceProvider = { [weak window] in [window].compactMap { $0 } }
        controller.setSelectedSessions(Set(sessions.map(\.id))); controller.setScope(.selectedSessions)
        var confirmations = 0
        controller.approveDelivery = { _, _ in confirmations += 1; return false }
        controller.composer.replaceDraft(with: "printf SENT > composer-sent")
        controller.composer.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
        controller.composer.breakUndoCoalescing()
        XCTAssertTrue(try XCTUnwrap(controller.composer.undoManager).canUndo)
        controller.sendComposer()
        XCTAssertEqual(confirmations, 0)
        XCTAssertTrue(controller.composer.string.isEmpty)
        XCTAssertFalse(try XCTUnwrap(controller.composer.undoManager).canUndo)
        XCTAssertFalse(try XCTUnwrap(controller.composer.undoManager).canRedo)
        try await wait { homes.allSatisfy { FileManager.default.fileExists(atPath: $0.appendingPathComponent("composer-sent").path) } }
        for home in homes { XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("composer-sent"), encoding: .utf8), "SENT") }
        controller.useCommand(QuickCommand(name: "危险标记测试", text: "printf BLOCKED > must-not-exist", mode: .execute, dangerous: true),
                              scope: .selectedSessions, selected: Set(sessions.map(\.id)))
        XCTAssertEqual(confirmations, 1)
        for home in homes { XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("must-not-exist").path)) }
        controller.useCommand(QuickCommand(name: "取消后保留编辑", text: "printf BLOCKED > must-not-exist", mode: .preview, dangerous: true),
                              scope: .selectedSessions, selected: Set(sessions.map(\.id)))
        controller.composer.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
        controller.composer.breakUndoCoalescing()
        let draft = controller.composer.string
        controller.sendComposer()
        XCTAssertEqual(confirmations, 2); XCTAssertEqual(controller.composer.string, draft)
        XCTAssertTrue(try XCTUnwrap(controller.composer.undoManager).canUndo)
        controller.setScope(.activeSession); window.select(sessions[0].id)
        window.viewPreferences.setVisible(.composer, false)
        controller.useCommand(QuickCommand(name: "临时预览", text: "printf TEMP > temporary-target", mode: .preview),
                              scope: .selectedSessions, selected: [sessions[1].id])
        XCTAssertEqual(controller.scope, .activeSession); XCTAssertTrue(controller.hasTemporaryScope)
        XCTAssertTrue(window.viewPreferences.isVisible(.composer))
        XCTAssertEqual(controller.currentPlan()?.recipients.map(\.sessionID), [sessions[1].id])
        for home in homes { XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("temporary-target").path)) }
        controller.sendComposer()
        try await wait { FileManager.default.fileExists(atPath: homes[1].appendingPathComponent("temporary-target").path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: homes[0].appendingPathComponent("temporary-target").path))
        XCTAssertFalse(controller.hasTemporaryScope); XCTAssertEqual(controller.currentPlan()?.scope, .activeSession)
        controller.useCommand(QuickCommand(name: "原范围", text: "printf BASE > ordinary-target", mode: .execute), scope: .activeSession)
        try await wait { FileManager.default.fileExists(atPath: homes[0].appendingPathComponent("ordinary-target").path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: homes[1].appendingPathComponent("ordinary-target").path))
        controller.useCommand(QuickCommand(name: "已失效预览", text: "echo NEVER", mode: .preview),
                              scope: .selectedSessions, selected: [sessions[1].id])
        XCTAssertFalse(try XCTUnwrap(controller.composer.undoManager).canUndo)
        controller.composer.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
        controller.composer.breakUndoCoalescing()
        sessions[1].close(); try await wait { sessions[1].state == .closed }
        XCTAssertTrue(controller.composer.string.isEmpty); XCTAssertFalse(controller.hasTemporaryScope)
        XCTAssertFalse(try XCTUnwrap(controller.composer.undoManager).canUndo)
        XCTAssertEqual(confirmations, 2)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate())
        guard predicate() else { throw ConfigurationError("Composer PTY test timed out") }
    }
}
#endif
