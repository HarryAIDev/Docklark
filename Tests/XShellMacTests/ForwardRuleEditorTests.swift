import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ForwardRuleEditorTests: XCTestCase {
    private func fixture(rules: [SSHPortForward] = []) throws -> ToolCenterController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        var profile = ConnectionProfile(name: "Forwarding test", host: "example.invalid", username: "demo")
        var options = ConnectionOptions()
        options.forwards = rules
        profile.sshOptions = options
        XCTAssertTrue(store.upsert(profile))
        let workspace = SessionWindowController(store: store, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false))
        workspace.open(profile, startImmediately: false)
        let tools = ToolCenterController(store: store)
        tools.preferredWorkspace = workspace
        tools.show(.forwarding)
        addTeardownBlock { @MainActor in
            tools.close()
            workspace.close()
            try? FileManager.default.removeItem(at: directory)
        }
        return tools
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func openEditor(_ tools: ToolCenterController, existing: Bool = false,
                            response: NSApplication.ModalResponse = .alertSecondButtonReturn,
                            inspect: @escaping (NSAlert, NSGridView) throws -> Void) throws {
        var presented = false
        tools.runForwardEditor = { alert in
            presented = true
            alert.layout()
            defer { alert.window.orderOut(nil) }
            do {
                let form = try XCTUnwrap(alert.accessoryView as? NSGridView)
                try inspect(alert, form)
                return response
            } catch {
                XCTFail("Could not inspect forwarding editor: \(error)")
                return .alertSecondButtonReturn
            }
        }
        let root = try XCTUnwrap(tools.window?.contentView)
        if existing {
            let table = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTableView }.first)
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        let title = existing ? toolText("编辑规则…", "Edit rule…") : toolText("新增规则…", "New rule…")
        let button = try XCTUnwrap(descendants(root).compactMap { $0 as? ToolActionButton }.first { $0.title == title })
        button.performClick(nil)
        XCTAssertTrue(presented)
    }

    private func assertLayout(_ alert: NSAlert, _ form: NSGridView) throws {
        let root = try XCTUnwrap(alert.window.contentView)
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(form.numberOfRows, 6)
        XCTAssertGreaterThanOrEqual(form.bounds.width, 420)
        XCTAssertGreaterThanOrEqual(form.bounds.height, 180)
        XCTAssertFalse(form.hasAmbiguousLayout)
        var frames: [NSRect] = []
        for row in 0..<form.numberOfRows {
            for column in 0..<form.numberOfColumns {
                let control = try XCTUnwrap(form.cell(atColumnIndex: column, rowIndex: row).contentView)
                if column == 0 && row == 5 { continue }
                let frame = control.convert(control.bounds, to: form)
                XCTAssertTrue(form.bounds.insetBy(dx: -1, dy: -1).contains(frame), "Clipped control: \(control)")
                XCTAssertGreaterThanOrEqual(frame.height + 0.5, max(1, control.fittingSize.height))
                XCTAssertFalse(control.isHiddenOrHasHiddenAncestor)
                XCTAssertFalse(control.hasAmbiguousLayout)
                if column == 1 && row < 5 {
                    XCTAssertGreaterThanOrEqual(frame.width, 300)
                } else {
                    XCTAssertGreaterThanOrEqual(frame.width + 1, control.fittingSize.width)
                }
                for other in frames { XCTAssertFalse(frame.intersects(other), "Overlapping form controls") }
                frames.append(frame)
            }
        }
        let accessoryFrame = form.convert(form.bounds, to: root)
        XCTAssertTrue(root.bounds.contains(accessoryFrame))
        for button in alert.buttons {
            XCTAssertFalse(accessoryFrame.intersects(button.convert(button.bounds, to: root)), "Form overlaps dialog buttons")
        }
    }

    func testNewRuleShowsAllFieldsWithoutClippingInBothAppearances() throws {
        let tools = try fixture()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try openEditor(tools) { alert, form in
                alert.window.appearance = NSAppearance(named: appearance)
                try self.assertLayout(alert, form)
            }
        }
        XCTAssertEqual(tools.store.value.connections.first?.sshOptions?.forwards, [])
    }

    func testExistingRuleShowsValuesAndCancellingPreservesEveryKind() throws {
        for kind in SSHPortForward.Kind.allCases {
            var rule = SSHPortForward(kind: kind, listenPort: 15432, destinationHost: "db.example.invalid", destinationPort: 5432)
            rule.id = UUID()
            rule.name = "数据库转发 / Database forwarding"
            rule.startWithSession = false
            let tools = try fixture(rules: [rule])
            try openEditor(tools, existing: true) { alert, form in
                try self.assertLayout(alert, form)
                XCTAssertEqual((form.cell(atColumnIndex: 1, rowIndex: 0).contentView as? NSTextField)?.stringValue, rule.name)
                XCTAssertEqual((form.cell(atColumnIndex: 1, rowIndex: 1).contentView as? NSPopUpButton)?.titleOfSelectedItem, kind.title)
                XCTAssertEqual((form.cell(atColumnIndex: 1, rowIndex: 2).contentView as? NSTextField)?.stringValue, "15432")
                XCTAssertEqual((form.cell(atColumnIndex: 1, rowIndex: 3).contentView as? NSTextField)?.stringValue, rule.destinationHost)
                XCTAssertEqual((form.cell(atColumnIndex: 1, rowIndex: 4).contentView as? NSTextField)?.stringValue, "5432")
                XCTAssertEqual((form.cell(atColumnIndex: 1, rowIndex: 5).contentView as? NSButton)?.state, .off)
                (form.cell(atColumnIndex: 1, rowIndex: 0).contentView as? NSTextField)?.stringValue = "Unsaved"
            }
            XCTAssertEqual(tools.store.value.connections.first?.sshOptions?.forwards, [rule])
        }
    }

    func testNewAndEditedRulesSaveThroughToolCenter() throws {
        let tools = try fixture()
        try openEditor(tools, response: .alertFirstButtonReturn) { _, form in
            let name = try XCTUnwrap(form.cell(atColumnIndex: 1, rowIndex: 0).contentView as? NSTextField)
            name.stringValue = "Database"
            (form.cell(atColumnIndex: 1, rowIndex: 2).contentView as? NSTextField)?.stringValue = "15432"
            (form.cell(atColumnIndex: 1, rowIndex: 3).contentView as? NSTextField)?.stringValue = "db.example.invalid"
            (form.cell(atColumnIndex: 1, rowIndex: 4).contentView as? NSTextField)?.stringValue = "5432"
            (form.cell(atColumnIndex: 1, rowIndex: 5).contentView as? NSButton)?.state = .off
        }
        let created = try XCTUnwrap(tools.store.value.connections.first?.sshOptions?.forwards?.first)
        XCTAssertNotNil(created.id)
        XCTAssertEqual(created.name, "Database")
        XCTAssertEqual(created.specification, "127.0.0.1:15432:db.example.invalid:5432")
        XCTAssertFalse(created.startsAutomatically)
        try openEditor(tools, existing: true, response: .alertFirstButtonReturn) { _, form in
            (form.cell(atColumnIndex: 1, rowIndex: 0).contentView as? NSTextField)?.stringValue = "Updated database"
            (form.cell(atColumnIndex: 1, rowIndex: 1).contentView as? NSPopUpButton)?.selectItem(at: 1)
            (form.cell(atColumnIndex: 1, rowIndex: 2).contentView as? NSTextField)?.stringValue = "25432"
            (form.cell(atColumnIndex: 1, rowIndex: 5).contentView as? NSButton)?.state = .on
        }
        let rules = try XCTUnwrap(tools.store.file.load().connections.first?.sshOptions?.forwards)
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules.first?.id, created.id)
        XCTAssertEqual(rules.first?.name, "Updated database")
        XCTAssertEqual(rules.first?.kind, .remote)
        XCTAssertEqual(rules.first?.listenPort, 25432)
        XCTAssertEqual(rules.first?.destinationHost, created.destinationHost)
        XCTAssertEqual(rules.first?.destinationPort, created.destinationPort)
        XCTAssertEqual(rules.first?.startsAutomatically, true)
    }
}
