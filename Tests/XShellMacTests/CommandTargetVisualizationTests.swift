import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class CommandTargetVisualizationTests: XCTestCase {
    private func workspace(store: CatalogStore? = nil) throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-targets-\(UUID())")
        let suite = "Docklark.Targets.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let window = SessionWindowController(store: store ?? CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false,
            opacity: WindowOpacitySettings(defaults: defaults), viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        window.showWindow(nil); window.window?.setContentSize(NSSize(width: 1280, height: 820))
        window.commandController.reportMessage = { title, detail in XCTFail("Unexpected rejection: \(title): \(detail)") }
        addTeardownBlock { @MainActor in
            window.window?.close(); defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return window
    }
    private func add(_ name: String, folder: String = "默认", to window: SessionWindowController) throws -> SSHSession {
        let profile = ConnectionProfile(name: name, host: "\(UUID().uuidString).example.test", username: "demo", group: folder)
        XCTAssertTrue(window.store.upsert(profile)); window.open(profile, startImmediately: false)
        return try XCTUnwrap(window.selected)
    }
    private func fixture(_ name: String, folder: String, in window: SessionWindowController) throws -> TerminalFixture {
        let fixture = try TerminalFixture(); addTeardownBlock { await fixture.cleanup() }
        var profile = fixture.session.profile; profile.name = name; profile.group = folder
        XCTAssertTrue(window.store.upsert(profile)); fixture.session.displayName = name
        var layout = window.layout; layout.insert(fixture.session.id, in: layout.activePane)
        window.applyMovedLayout(layout, receiving: .ssh(fixture.session))
        return fixture
    }
    private func connect(_ fixture: TerminalFixture) async throws {
        let name = fixture.session.displayName
        try await fixture.local()
        let port = try fixture.startServer(); try await Task.sleep(for: .milliseconds(200))
        fixture.type(fixture.connectCommand(port: port)); try await fixture.wait { fixture.session.state == .connected }
        fixture.session.displayName = name
    }
    private func targetButton(_ id: UUID, in window: SessionWindowController) throws -> SessionTabButton {
        try XCTUnwrap(window.panes.values.flatMap(\.tabButtons).first { $0.sessionID == id })
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func capture(_ view: NSView, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["XSHELL_COMMAND_TARGET_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: path); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
    }

    func testFolderMenuInheritanceOverridesAndColorEditsDoNotInvalidateDraft() throws {
        let window = try workspace(), session = try add("生产服务器", folder: "生产/云", to: window)
        let controller = window.commandController, generation = session.inputGeneration
        controller.selectCommandTargets([session.id]); controller.composer.string = "echo retain-draft"
        let manager = CatalogManagerController(kind: .connections, store: window.store)
        defer { manager.window?.close() }
        let menu = manager.makeFolderColorMenu(for: "生产")
        let red = try XCTUnwrap(menu.item(withTitle: L10n.text("common.red")))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(red.action), to: red.target, from: red))
        XCTAssertEqual(session.tabAppearance.color, 0xE57373)
        XCTAssertEqual(controller.targetPresentation?.entries.first?.folderColor, 0xE57373)
        XCTAssertEqual(controller.composer.string, "echo retain-draft"); XCTAssertEqual(session.inputGeneration, generation)
        window.setTabColor(0x64B5F6, for: session.id)
        XCTAssertTrue(window.store.modify { $0.connections[0].tabColorRGB = 0x81C784 })
        XCTAssertEqual(session.tabAppearance.color, 0x64B5F6)
        window.setTabColor(nil, for: session.id); XCTAssertEqual(session.tabAppearance.color, 0x81C784)
        XCTAssertTrue(window.store.modify { $0.connections[0].tabColorRGB = nil })
        XCTAssertEqual(session.tabAppearance.color, 0xE57373)
        XCTAssertTrue(window.store.modify { try $0.renameConnectionFolder("生产", to: "客户/正式") })
        XCTAssertEqual(controller.targetPresentation?.entries.first?.folder, "客户/正式/云")
        XCTAssertEqual(session.tabAppearance.color, 0xE57373)
        XCTAssertEqual(controller.composer.string, "echo retain-draft")
    }

    func testOrdinaryActiveSessionHidesIndicatorsAfterTabChangesAndExitingBatch() throws {
        let window = try workspace()
        let a = try add("普通单会话不显示额外发送提示", to: window), b = try add("第二个会话", to: window)
        let controller = window.commandController
        CommandTargetHighlights.activate(controller)
        for session in [a, b, a] {
            window.select(session.id)
            XCTAssertEqual(controller.currentPlan()?.recipients.map(\.sessionID), [session.id])
            for id in [a.id, b.id] { XCTAssertFalse(try targetButton(id, in: window).commandTarget.isTarget) }
            XCTAssertTrue(try XCTUnwrap(window.panes[window.layout.activePane]).commandTargetBorder.isHidden)
        }
        let content = try XCTUnwrap(window.window?.contentView)
        content.layoutSubtreeIfNeeded()
        let ordinaryWidth = try targetButton(a.id, in: window).bounds.width
        controller.selectCommandTargets([a.id])
        content.layoutSubtreeIfNeeded()
        XCTAssertTrue(try targetButton(a.id, in: window).commandTarget.isPrimary)
        XCTAssertTrue(try targetButton(a.id, in: window).commandTarget.isBlocked)
        XCTAssertFalse(try XCTUnwrap(window.panes[window.layout.activePane]).commandTargetBorder.isHidden)
        XCTAssertGreaterThan(try targetButton(a.id, in: window).bounds.width, ordinaryWidth)
        controller.targetSummary.exitButton.performClick(nil)
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.scope, .activeSession)
        XCTAssertFalse(try targetButton(a.id, in: window).commandTarget.isTarget)
        XCTAssertEqual(try targetButton(a.id, in: window).bounds.width, ordinaryWidth)
        XCTAssertTrue(try XCTUnwrap(window.panes[window.layout.activePane]).commandTargetBorder.isHidden)
    }

    func testTemporaryActiveSessionHighlightsUntilCancelOrSendIncludingOtherWindowSource() async throws {
        let window = try workspace(), other = try workspace(store: window.store)
        let target = try fixture("临时发送目标", folder: "测试", in: window)
        try await target.local()
        let controller = window.commandController
        CommandTargetHighlights.activate(controller)
        let pane = try XCTUnwrap(window.panes[window.layout.activePane])
        let command = QuickCommand(name: "临时预览", text: ": temporary-target-preview", mode: .preview)
        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.window?.appearance = NSAppearance(named: appearance)
            XCTAssertFalse(try targetButton(target.session.id, in: window).commandTarget.isTarget)
            XCTAssertTrue(pane.commandTargetBorder.isHidden)
            try capture(try XCTUnwrap(window.window?.contentView), name: "ordinary-single-\(theme)")
            controller.useCommand(command, scope: .activeSession)
            XCTAssertTrue(controller.hasTemporaryScope)
            XCTAssertEqual(controller.targetPresentation?.scope, .activeSession)
            XCTAssertTrue(try targetButton(target.session.id, in: window).commandTarget.isPrimary)
            XCTAssertFalse(try targetButton(target.session.id, in: window).commandTarget.isBlocked)
            XCTAssertFalse(pane.commandTargetBorder.isHidden)
            try capture(try XCTUnwrap(window.window?.contentView), name: "temporary-single-\(theme)")
            CommandTargetHighlights.activate(other.commandController)
            let secondary = try targetButton(target.session.id, in: window).commandTarget
            XCTAssertFalse(secondary.isPrimary)
            XCTAssertEqual(secondary.otherSources, [try XCTUnwrap(controller.targetPresentation).sourceTitle])
            XCTAssertFalse(pane.commandTargetBorder.isHidden)
            controller.cancelTemporaryCommand()
            XCTAssertFalse(try targetButton(target.session.id, in: window).commandTarget.isTarget)
            XCTAssertTrue(pane.commandTargetBorder.isHidden)
            CommandTargetHighlights.activate(controller)
        }
        controller.useCommand(command, scope: .activeSession)
        controller.sendComposer()
        try await target.wait { target.output.contains("temporary-target-preview") }
        XCTAssertFalse(controller.hasTemporaryScope)
        XCTAssertFalse(try targetButton(target.session.id, in: window).commandTarget.isTarget)
        XCTAssertTrue(pane.commandTargetBorder.isHidden)
    }

    func testPreservedSingleTargetStaysHighlightedUntilTemporaryScopeIsCancelled() throws {
        let window = try workspace(), a = try add("原命令目标", to: window), b = try add("新激活会话", to: window)
        let controller = window.commandController
        window.select(a.id); CommandTargetHighlights.activate(controller)
        controller.composer.replaceDraft(with: "echo retained-target")
        controller.preserveDraftForTabNavigation(); window.select(b.id)
        XCTAssertTrue(controller.hasTemporaryScope)
        XCTAssertEqual(controller.scope, .activeSession)
        XCTAssertEqual(controller.currentPlan()?.recipients.map(\.sessionID), [a.id])
        XCTAssertTrue(try targetButton(a.id, in: window).commandTarget.isPrimary)
        XCTAssertFalse(try targetButton(b.id, in: window).commandTarget.isTarget)
        XCTAssertTrue(try XCTUnwrap(window.panes[window.layout.activePane]).commandTargetBorder.isHidden)
        window.select(a.id)
        XCTAssertFalse(try XCTUnwrap(window.panes[window.layout.activePane]).commandTargetBorder.isHidden)
        controller.cancelTemporaryCommand()
        XCTAssertFalse(controller.hasTemporaryScope)
        XCTAssertFalse(try targetButton(a.id, in: window).commandTarget.isTarget)
        XCTAssertTrue(try XCTUnwrap(window.panes[window.layout.activePane]).commandTargetBorder.isHidden)
    }

    func testSixScopesPreserveDeliveryAndHighlightOnlyExplicitTargets() async throws {
        let first = try workspace(), second = try workspace(store: first.store)
        let a = try fixture("web-a", folder: "生产/云", in: first)
        let b = try fixture("web-b", folder: "测试", in: first)
        let local = try fixture("local", folder: "生产/云", in: first)
        let c = try fixture("web-a", folder: "生产/云", in: second)
        for fixture in [a, b, c] { try await connect(fixture) }
        try await local.local()
        let originalPane = first.layout.activePane
        XCTAssertTrue(SessionMoveCoordinator.shared.move(b.session.id, from: first, to: first, pane: originalPane, edge: .right))
        first.select(a.session.id)
        let controller = first.commandController
        controller.setSelectedSessions([b.session.id, c.session.id, local.session.id])
        let expected: [(CommandSendScope, Set<UUID>)] = [
            (.activeSession, [a.session.id]), (.currentWindow, [a.session.id, b.session.id]),
            (.allWindows, [a.session.id, b.session.id, c.session.id]),
            (.selectedSessions, [b.session.id, c.session.id, local.session.id]),
            (.currentPane, [a.session.id]), (.visibleSessions, [a.session.id, b.session.id])
        ]
        for (scope, ids) in expected {
            controller.setScope(scope); CommandTargetHighlights.activate(controller)
            let plan = try XCTUnwrap(controller.currentPlan()), presentation = try XCTUnwrap(controller.targetPresentation)
            XCTAssertEqual(Set(plan.recipients.map(\.sessionID)), ids, "\(scope)")
            XCTAssertEqual(presentation.targetIDs, ids, "\(scope)"); XCTAssertEqual(presentation.canSend, plan.canSend)
            let highlightedIDs: Set<UUID> = scope == .activeSession ? [] : ids
            for (window, fixtures) in [(first, [a, b, local]), (second, [c])] {
                for fixture in fixtures {
                    XCTAssertEqual(try targetButton(fixture.session.id, in: window).commandTarget.isPrimary, highlightedIDs.contains(fixture.session.id))
                }
                for pane in window.panes.values {
                    let highlighted = pane.state?.selected.map(highlightedIDs.contains) ?? false
                    XCTAssertEqual(pane.commandTargetBorder.highlight.isPrimary, highlighted)
                    XCTAssertEqual(pane.commandTargetBorder.isHidden, !highlighted)
                    XCTAssertNil(pane.commandTargetBorder.hitTest(.zero))
                }
            }
        }
        controller.selectCommandTargets([a.session.id, c.session.id])
        let before = try XCTUnwrap(controller.currentPlan()), ticket = c.session.inputGeneration
        XCTAssertTrue(SessionMoveCoordinator.shared.move(c.session.id, from: second, to: first, pane: originalPane))
        CommandTargetHighlights.activate(controller)
        XCTAssertEqual(c.session.inputGeneration, ticket); XCTAssertTrue(c.session.isRunning)
        XCTAssertTrue(before.canDeliver(comparedWith: try XCTUnwrap(controller.currentPlan())))
        XCTAssertEqual(controller.targetPresentation?.targetIDs, [a.session.id, c.session.id])
        let nonce = UUID().uuidString, marker = "DL_TARGET_\(nonce)_DONE"
        controller.composer.string = "printf 'DL_TARGET_%s_DONE\\n' '\(nonce)'"
        controller.sendComposer()
        for fixture in [a, c] { try await fixture.wait { fixture.output.contains(marker) } }
        XCTAssertFalse(b.output.contains(marker)); XCTAssertFalse(local.output.contains(marker))
        XCTAssertTrue(controller.composer.string.isEmpty)
    }

    func testDirectorySelectionUsesFilteredSnapshotAndLeavesLocalSessionsIndividual() async throws {
        let window = try workspace()
        let a = try fixture("alpha-web", folder: "生产/云", in: window)
        let b = try fixture("beta-web", folder: "生产/云/集群", in: window)
        let local = try fixture("alpha-local", folder: "生产/云", in: window)
        try await connect(a); try await connect(b); try await local.local()
        window.select(b.session.id)
        let controller = window.commandController
        controller.selectCommandTargets([])
        controller.showCommandTargets(selecting: true)
        let picker = try XCTUnwrap(controller.targetPicker)
        picker.search.stringValue = "alpha"; picker.present(selecting: true); defer { picker.close() }
        let row = try XCTUnwrap(picker.rows.firstIndex { if case .folder("生产", _, _) = $0 { return true }; return false })
        picker.toggle(row: row)
        XCTAssertEqual(controller.selectedSessionIDs, [a.session.id])
        picker.search.stringValue = ""; picker.reload()
        XCTAssertEqual(controller.selectedSessionIDs, [a.session.id])
        let added = try add("new-web", folder: "生产/云", to: window)
        XCTAssertFalse(controller.selectedSessionIDs.contains(added.id)); XCTAssertFalse(controller.selectedSessionIDs.contains(b.session.id))
        let localRow = try XCTUnwrap(picker.rows.firstIndex { if case .session(let entry) = $0 { return entry.id == local.session.id }; return false })
        let table = try XCTUnwrap(descendants(try XCTUnwrap(picker.window?.contentView)).compactMap { $0 as? NSTableView }.first)
        let cell = try XCTUnwrap(picker.tableView(table, viewFor: table.tableColumns.first, row: localRow))
        let checkbox = try XCTUnwrap((cell as? NSStackView)?.arrangedSubviews.first as? ActionButton)
        checkbox.performClick(nil)
        XCTAssertEqual(controller.selectedSessionIDs, [a.session.id, local.session.id])
        checkbox.performClick(nil)
        XCTAssertEqual(controller.selectedSessionIDs, [a.session.id])
    }

    func testClosedTargetKeepsItsNameAndBlocksWholePlanUntilExplicitlyRemoved() async throws {
        let first = try workspace(), second = try workspace(store: first.store)
        let local = try fixture("ready-local", folder: "测试", in: first); try await local.local()
        let target = try add("关闭后仍应可辨认", folder: "生产", to: second)
        let controller = first.commandController
        controller.selectCommandTargets([local.session.id, target.id]); controller.composer.string = "old-draft"
        second.window?.close()
        let missing = try XCTUnwrap(controller.targetPresentation?.entries.first { $0.id == target.id })
        XCTAssertTrue(missing.isMissing); XCTAssertEqual(missing.name, "关闭后仍应可辨认")
        XCTAssertEqual(controller.selectedSessionIDs, [local.session.id, target.id])
        XCTAssertFalse(try XCTUnwrap(controller.currentPlan()).canSend)
        XCTAssertTrue(controller.composer.string.isEmpty)
        let picker = CommandTargetPickerController(commandOwner: controller); picker.present(selecting: true); defer { picker.close() }
        let row = try XCTUnwrap(picker.rows.firstIndex { if case .session(let entry) = $0 { return entry.id == target.id }; return false })
        picker.toggle(row: row)
        XCTAssertEqual(controller.selectedSessionIDs, [local.session.id]); XCTAssertTrue(try XCTUnwrap(controller.currentPlan()).canSend)
    }

    func testReconnectInvalidatesDraftButPreservesExplicitTargetAndReadinessRecovers() async throws {
        let window = try workspace(), fixture = try fixture("reconnect", folder: "测试", in: window)
        try await connect(fixture)
        let controller = window.commandController
        controller.selectCommandTargets([fixture.session.id]); controller.composer.string = "must-not-replay"
        let previous = try XCTUnwrap(controller.currentPlan()), ticket = fixture.session.inputGeneration
        fixture.session.reconnect()
        XCTAssertNotEqual(fixture.session.inputGeneration, ticket)
        XCTAssertTrue(controller.composer.string.isEmpty)
        XCTAssertEqual(controller.selectedSessionIDs, [fixture.session.id])
        XCTAssertFalse(try XCTUnwrap(controller.currentPlan()).canSend)
        XCTAssertEqual(controller.targetPresentation?.entries.first?.canSend, false)
        try await fixture.wait { fixture.session.state == .connected }
        XCTAssertTrue(try XCTUnwrap(controller.currentPlan()).canSend)
        XCTAssertFalse(previous.canDeliver(comparedWith: try XCTUnwrap(controller.currentPlan())))
    }

    func testSourcesRemainIndependentAndSwitchingForegroundDoesNotUnionSelections() throws {
        let first = try workspace(), second = try workspace(store: first.store)
        let a = try add("same-name", to: first), b = try add("same-name", to: second)
        first.commandController.selectCommandTargets([a.id])
        second.commandController.selectCommandTargets([b.id])
        CommandTargetHighlights.activate(first.commandController)
        XCTAssertTrue(try targetButton(a.id, in: first).commandTarget.isPrimary)
        XCTAssertFalse(try targetButton(b.id, in: second).commandTarget.isPrimary)
        XCTAssertEqual(try targetButton(b.id, in: second).commandTarget.otherSources, [try XCTUnwrap(second.commandController.targetPresentation).sourceTitle])
        CommandTargetHighlights.activate(second.commandController)
        XCTAssertFalse(try targetButton(a.id, in: first).commandTarget.isPrimary)
        XCTAssertTrue(try targetButton(b.id, in: second).commandTarget.isPrimary)
        XCTAssertEqual(first.commandController.selectedSessionIDs, [a.id]); XCTAssertEqual(second.commandController.selectedSessionIDs, [b.id])
        first.commandController.setScope(.activeSession); CommandTargetHighlights.activate(first.commandController)
        XCTAssertFalse(try targetButton(a.id, in: first).commandTarget.isTarget)
        XCTAssertEqual(try targetButton(b.id, in: second).commandTarget.otherSources, [try XCTUnwrap(second.commandController.targetPresentation).sourceTitle])
        second.commandController.setScope(.activeSession)
        XCTAssertFalse(try targetButton(b.id, in: second).commandTarget.isTarget)
        second.window?.close()
        XCTAssertFalse(CommandTargetHighlights.presentation(for: b.id).isTarget)
    }

    func testPickerKeepsKeyboardRowAndStopsEditingWhenScopeChanges() throws {
        let window = try workspace(), a = try add("A", folder: "测试", to: window), b = try add("B", folder: "生产", to: window)
        let controller = window.commandController
        controller.selectCommandTargets([]); controller.showCommandTargets(selecting: true)
        let picker = try XCTUnwrap(controller.targetPicker); defer { picker.close() }
        let table = try XCTUnwrap(descendants(try XCTUnwrap(picker.window?.contentView)).compactMap { $0 as? NSTableView }.first)
        let index = try XCTUnwrap(picker.rows.firstIndex { if case .session(let entry) = $0 { return entry.id == a.id }; return false })
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: picker.window?.windowNumber ?? 0, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        table.keyDown(with: key)
        XCTAssertEqual(controller.selectedSessionIDs, [a.id]); XCTAssertEqual(table.selectedRow, index)
        table.keyDown(with: key)
        XCTAssertTrue(controller.selectedSessionIDs.isEmpty); XCTAssertEqual(table.selectedRow, index)
        controller.setScope(.activeSession)
        XCTAssertFalse(picker.selecting)
        picker.toggle(row: index)
        XCTAssertTrue(controller.selectedSessionIDs.isEmpty); XCTAssertEqual(controller.currentPlan()?.recipients.first?.sessionID, b.id)
    }

    func testBatchSummaryHeightCompactLayoutThemesAndExit() throws {
        let window = try workspace()
        let a = try add("生产环境很长的会话名称用于检验省略与完整目标信息", folder: "生产/云", to: window)
        let b = try add("测试环境", folder: "测试", to: window)
        XCTAssertTrue(window.store.modify { catalog in
            try catalog.setConnectionFolderColor(0xE57373, for: "生产")
            try catalog.setConnectionFolderColor(0x64B5F6, for: "测试")
        })
        let controller = window.commandController
        XCTAssertTrue(controller.targetSummary.isHidden); XCTAssertEqual(controller.preferredHeight, 38)
        controller.setScope(.currentWindow)
        XCTAssertFalse(controller.targetSummary.isHidden); XCTAssertEqual(controller.targetPresentation?.entries.count, 0)
        XCTAssertEqual(controller.preferredHeight, 68)
        controller.selectCommandTargets([a.id])
        XCTAssertFalse(controller.targetSummary.isHidden); XCTAssertEqual(controller.targetPresentation?.entries.count, 1)
        let singleMinimum = try XCTUnwrap(window.window).contentMinSize.height
        window.window?.contentView?.layoutSubtreeIfNeeded()
        let ordinaryWidth = try targetButton(b.id, in: window).bounds.width
        controller.selectCommandTargets([a.id, b.id]); CommandTargetHighlights.activate(controller)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(try targetButton(b.id, in: window).bounds.width, ordinaryWidth)
        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.window?.appearance = NSAppearance(named: appearance)
            for (size, width) in [("wide", CGFloat(1280)), ("compact", 620)] {
                window.window?.setContentSize(NSSize(width: width, height: 820)); window.window?.contentView?.layoutSubtreeIfNeeded()
                let summary = controller.targetSummary
                XCTAssertFalse(summary.hasAmbiguousLayout)
                XCTAssertGreaterThan(summary.showAllButton.frame.width, 20)
                XCTAssertLessThanOrEqual(summary.exitButton.convert(summary.exitButton.bounds, to: summary).maxX, summary.bounds.maxX + 1)
                try capture(try XCTUnwrap(window.window?.contentView), name: "targets-\(theme)-\(size)")
            }
        }
        controller.composer.string = String(repeating: "echo test\n", count: 30)
        XCTAssertEqual(controller.composer.enclosingScrollView?.frame.height, 26)
        controller.targetSummary.exitButton.performClick(nil)
        XCTAssertEqual(controller.scope, .activeSession); XCTAssertTrue(controller.targetSummary.isHidden)
        XCTAssertEqual(controller.preferredHeight, 38)
        XCTAssertEqual(window.window?.contentMinSize.height, singleMinimum - 30)
        window.viewPreferences.setVisible(.composer, false); XCTAssertEqual(controller.preferredHeight, 0)
    }
}
