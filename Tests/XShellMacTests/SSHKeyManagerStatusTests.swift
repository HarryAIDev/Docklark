import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class SSHKeyManagerStatusTests: XCTestCase {
    private func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
    private func fixture(names: [String] = ["测试"]) throws -> (SSHKeyManagerController, SSHKeyLibrary, [SSHKeyRecord], URL) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-key-ui-" + UUID().uuidString)
        let library = SSHKeyLibrary(directory: root.appendingPathComponent("Keys"))
        let records = try names.map { try library.generate(name: $0, algorithm: .ed25519, comment: "中文 🙂", passphrase: "") }
        let controller = SSHKeyManagerController(library: library)
        controller.messagePresenter = { _, _ in }; controller.confirmDeletion = { _ in true }
        addTeardownBlock { @MainActor in
            controller.window?.close(); try? FileManager.default.removeItem(at: root)
        }
        return (controller, library, records, root)
    }
    private func views(_ controller: SSHKeyManagerController) throws -> [NSView] {
        descendants(try XCTUnwrap(controller.window?.contentView))
    }
    private func table(_ controller: SSHKeyManagerController) throws -> NSTableView {
        try XCTUnwrap(views(controller).compactMap { $0 as? NSTableView }.first)
    }
    private func contains(_ text: String, in controller: SSHKeyManagerController) throws -> Bool {
        try views(controller).compactMap { $0 as? NSTextField }.contains { $0.stringValue == text }
    }
    private func deleteSelected(_ controller: SSHKeyManagerController) throws {
        let button = try XCTUnwrap(views(controller).compactMap { $0 as? ActionButton }
            .first { $0.title == L10n.text("common.delete_2") })
        button.handler?()
    }
    func testFailedImportThenDeletingLastKeyShowsDeletionSuccess() throws {
        let (controller, library, records, root) = try fixture()
        let invalid = root.appendingPathComponent("invalid"); try Data("not a key".utf8).write(to: invalid)
        controller.finishKeyOperation(Result { try library.importKey(from: invalid, name: "invalid", privateKey: true) })
        XCTAssertTrue(try contains(L10n.text("ssh_key_manager_controller.operation_incomplete"), in: controller))
        try table(controller).selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try deleteSelected(controller)
        XCTAssertTrue(try library.records().isEmpty); XCTAssertEqual(try table(controller).numberOfRows, 0)
        XCTAssertTrue(try contains(L10n.text("ssh_key_manager_controller.deleted", records[0].name), in: controller))
        XCTAssertFalse(try contains(L10n.text("ssh_key_manager_controller.operation_incomplete"), in: controller))
    }
    func testCancelledAndReferencedDeletionPreserveKeyAndReportCorrectResult() throws {
        let (controller, library, records, _) = try fixture()
        try table(controller).selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.confirmDeletion = { _ in false }; try deleteSelected(controller)
        XCTAssertEqual(try library.records().count, 1)
        XCTAssertTrue(try contains(L10n.text("ssh_key_manager_controller.keys_are_stored_locally_passphrases_are_never_saved_in"), in: controller))
        controller.confirmDeletion = { _ in true }
        controller.referenceProvider = { [library, records] in [library.privateKeyURL(records[0]).path] }
        try deleteSelected(controller)
        XCTAssertEqual(try library.records().count, 1)
        XCTAssertTrue(try contains(L10n.text("ssh_key_manager_controller.key_not_deleted"), in: controller))
        controller.referenceProvider = { [] }; try deleteSelected(controller)
        XCTAssertTrue(try contains(L10n.text("ssh_key_manager_controller.deleted", records[0].name), in: controller))
    }
    func testDeletedKeyWithBrokenRemainingMetadataReportsRefreshFailure() throws {
        let (controller, library, records, _) = try fixture(names: ["A", "B"])
        try table(controller).selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let broken = library.privateKeyURL(records[1]).deletingLastPathComponent().appendingPathComponent("metadata.json")
        try Data("{".utf8).write(to: broken)
        try deleteSelected(controller)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.privateKeyURL(records[0]).path))
        XCTAssertTrue(try contains(L10n.text("ssh_key_manager_controller.deleted_refresh_failed"), in: controller))
        XCTAssertFalse(try contains(L10n.text("ssh_key_manager_controller.deleted", records[0].name), in: controller))
    }
    func testCompletedOperationCannotOverwriteRefreshFailureWithSuccess() throws {
        let (controller, library, records, _) = try fixture()
        let next = try library.generate(name: "new", algorithm: .ed25519, comment: "test", passphrase: "")
        let broken = library.privateKeyURL(records[0]).deletingLastPathComponent().appendingPathComponent("metadata.json")
        try Data("{".utf8).write(to: broken)
        controller.finishKeyOperation(.success(next))
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.privateKeyURL(next).path))
        XCTAssertTrue(try contains(L10n.text("ssh_key_manager_controller.operation_completed_refresh_failed"), in: controller))
        XCTAssertFalse(try contains(L10n.text("ssh_key_manager_controller.completed", next.name), in: controller))
    }
    func testFingerprintCellsUseCachedDisplayAndMissingPublicKeyFallsBack() throws {
        let (controller, library, records, _) = try fixture()
        let table = try table(controller)
        let column = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "fingerprint" })
        let expected = records[0].displayFingerprint(publicKey: try library.publicKey(records[0]))
        try FileManager.default.removeItem(at: library.privateKeyURL(records[0]).deletingLastPathComponent().appendingPathComponent("key.pub"))
        let cached = try XCTUnwrap(controller.tableView(table, viewFor: column, row: 0) as? NSTextField)
        XCTAssertEqual(cached.stringValue, expected); XCTAssertEqual(cached.toolTip, expected)
        controller.refresh()
        let fallback = try XCTUnwrap(controller.tableView(table, viewFor: column, row: 0) as? NSTextField)
        XCTAssertEqual(table.numberOfRows, 1); XCTAssertEqual(fallback.stringValue, records[0].fingerprint)
    }
}
