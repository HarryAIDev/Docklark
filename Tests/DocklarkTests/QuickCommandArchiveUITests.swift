import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class QuickCommandArchiveUITests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkCommandArchive-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func store() throws -> (CatalogStore, MemoryPasswordStorage) {
        _ = NSApplication.shared
        let backend = MemoryPasswordStorage()
        let store = CatalogStore(url: try temporaryDirectory().appendingPathComponent("catalog.json"), passwords: TestPasswords(backend: backend))
        store.reportError = { title, detail in XCTFail("Unexpected error: \(title): \(detail)") }
        return (store, backend)
    }

    private func manager(_ store: CatalogStore) -> CatalogManagerController {
        let manager = CatalogManagerController(kind: .commands, store: store)
        manager.showWindow(nil)
        addTeardownBlock { @MainActor in manager.window?.close() }
        return manager
    }

    private func button(_ id: String, in manager: CatalogManagerController) throws -> NSButton {
        let root = try XCTUnwrap(manager.window?.contentView)
        return try XCTUnwrap(descendants(root).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == id })
    }

    func testButtonsExportAllCommandsDespiteSelectionAndSearchWithoutAccessingVault() async throws {
        let (store, backend) = try store()
        var snippet = QuickCommand(name: "sensitive", mode: .send); snippet.secretReference = UUID()
        let regular = [QuickCommand(name: "first", text: "pwd"), QuickCommand(name: "second", group: "B", text: "date")]
        XCTAssertTrue(store.modify { $0.commands = regular + [snippet]; try $0.addCommandGroup("empty") })
        let manager = manager(store), controller = manager.commandArchiveController
        let root = try XCTUnwrap(manager.window?.contentView)
        let search = try XCTUnwrap(descendants(root).compactMap { $0 as? NSSearchField }.first)
        search.stringValue = "first"; manager.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        let table = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTableView }.first { $0.identifier?.rawValue == "Docklark.CatalogEntries" })
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let url = try temporaryDirectory().appendingPathComponent("commands.json")
        controller.chooseExportURL = { count, skipped in
            XCTAssertEqual(count, 2); XCTAssertEqual(skipped, 1); return url
        }
        var reports: [String] = []
        controller.reportResult = { title, _ in reports.append(title) }
        let export = try button("Docklark.Commands.Export", in: manager)
        export.performClick(nil)
        XCTAssertFalse(export.isEnabled)
        XCTAssertFalse(try button("Docklark.Commands.Import", in: manager).isEnabled)
        await controller.task?.value
        XCTAssertTrue(export.isEnabled)
        XCTAssertEqual(try QuickCommandArchive.decode(Data(contentsOf: url)).commands, regular)
        XCTAssertTrue(try QuickCommandArchive.decode(Data(contentsOf: url)).groups.contains("empty"))
        XCTAssertEqual(reports, [L10n.text("command_archive.export_finished")])
        // NSSavePanel's replace action must work for a previously exported JSON file.
        try Data("previous export".utf8).write(to: url)
        controller.exportCommands(); await controller.task?.value
        XCTAssertEqual(try QuickCommandArchive.decode(Data(contentsOf: url)).commands, regular)
        XCTAssertEqual(reports.count, 2)
        XCTAssertEqual(backend.snapshot().reads, 0); XCTAssertEqual(backend.snapshot().writes, 0)
    }

    func testImportPersistsAndRefreshesManagersAndWorkspaceWithoutExecutingCommands() async throws {
        let (store, backend) = try store()
        let original = QuickCommand(name: "local", text: "pwd")
        XCTAssertTrue(store.modify { $0.commands = [original] })
        let first = manager(store), second = manager(store)
        let suite = "Docklark.CommandArchive." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            showsStartPage: false, viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        defer { workspace.window?.close() }
        var imported = QuickCommand(name: "imported", group: "new group", text: "echo fixture", mode: .execute, dangerous: true)
        imported.pinned = true
        var source = Catalog(); source.commands = [original, imported]; source.commandGroups = ["empty"]
        let url = try temporaryDirectory().appendingPathComponent("commands.json")
        try QuickCommandArchive(catalog: source).encoded().write(to: url)
        let controller = first.commandArchiveController
        controller.chooseImportURL = { url }
        var reports: [String] = []; controller.reportResult = { title, _ in reports.append(title) }
        try button("Docklark.Commands.Import", in: first).performClick(nil)
        await controller.task?.value
        XCTAssertEqual(store.value.commands, [original, imported])
        XCTAssertEqual(try store.file.load(), store.value)
        XCTAssertEqual(reports, [L10n.text("command_archive.import_finished")])
        for manager in [first, second] {
            let root = try XCTUnwrap(manager.window?.contentView)
            let table = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTableView }.first { $0.identifier?.rawValue == "Docklark.CatalogEntries" })
            XCTAssertEqual(table.numberOfRows, 2)
        }
        let bar = descendants(workspace.commandController.quickCommandsBar)
        let picker = try XCTUnwrap(bar.compactMap { $0 as? NSPopUpButton }.first { $0.identifier?.rawValue == "Docklark.Workspace.CommandGroups" })
        XCTAssertTrue(picker.itemArray.contains { $0.representedObject as? String == "empty" })
        XCTAssertTrue(bar.compactMap { $0 as? NSButton }.contains { $0.title == "⚠ " + imported.name })
        XCTAssertEqual(workspace.commandController.composer.string, "")
        XCTAssertEqual(backend.snapshot().reads, 0); XCTAssertEqual(backend.snapshot().writes, 0)
    }

    func testInvalidImportAndCancelledOperationsLeaveCatalogAndDiskUnchanged() async throws {
        let (store, _) = try store()
        XCTAssertTrue(store.modify { $0.commands = [QuickCommand(name: "keep", text: "pwd")] })
        let original = store.value, before = try Data(contentsOf: store.file.url)
        let manager = manager(store), controller = manager.commandArchiveController
        let url = try temporaryDirectory().appendingPathComponent("invalid.json")
        try Data(#"{"format":"Docklark.connections","version":1}"#.utf8).write(to: url)
        controller.chooseImportURL = { url }
        var reports: [String] = []; controller.reportResult = { title, _ in reports.append(title) }
        controller.importCommands(); await controller.task?.value
        XCTAssertEqual(reports, [L10n.text("command_archive.import_failed")])
        controller.chooseImportURL = { nil }; controller.importCommands()
        controller.chooseExportURL = { _, _ in nil }; controller.exportCommands()
        XCTAssertNil(controller.task)
        XCTAssertEqual(store.value, original); XCTAssertEqual(try Data(contentsOf: store.file.url), before)
        // Cancellation after file selection must stop before publishing imported data.
        var source = Catalog(); source.commands = [QuickCommand(name: "cancelled", text: "ls")]
        try QuickCommandArchive(catalog: source).encoded().write(to: url)
        controller.chooseImportURL = { url }; controller.importCommands(); controller.cancel()
        await controller.task?.value
        XCTAssertEqual(store.value, original); XCTAssertEqual(try Data(contentsOf: store.file.url), before)
        XCTAssertEqual(reports.count, 1)
        let cancelledExport = try temporaryDirectory().appendingPathComponent("cancelled.json")
        controller.chooseExportURL = { _, _ in cancelledExport }; controller.exportCommands(); controller.cancel()
        await controller.task?.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledExport.path))
    }

    func testCombinedCatalogSizeFailurePreservesSavedConfiguration() async throws {
        let (store, _) = try store()
        let text = String(repeating: "x", count: 65_536)
        XCTAssertTrue(store.modify { $0.commands = (0..<66).map { QuickCommand(name: "local \($0)", text: text) } })
        let original = store.value, before = try Data(contentsOf: store.file.url)
        var source = Catalog(); source.commands = (0..<66).map { QuickCommand(name: "import \($0)", text: text) }
        let url = try temporaryDirectory().appendingPathComponent("commands.json")
        try QuickCommandArchive(catalog: source).encoded().write(to: url)
        let manager = manager(store), controller = manager.commandArchiveController
        controller.chooseImportURL = { url }
        var errors = 0; store.reportError = { _, _ in errors += 1 }
        controller.reportResult = { title, detail in XCTFail("Import must not report success: \(title): \(detail)") }
        controller.importCommands(); await controller.task?.value
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(store.value, original); XCTAssertEqual(try Data(contentsOf: store.file.url), before)
    }
}
