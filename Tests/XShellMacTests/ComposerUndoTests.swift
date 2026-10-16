import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ComposerUndoTests: XCTestCase {
    private func workspace() throws -> SessionWindowController {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "Docklark.UndoTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let workspace = SessionWindowController(store: CatalogStore(url: root.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false),
            viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        workspace.window?.makeFirstResponder(workspace.commandController.composer)
        addTeardownBlock { @MainActor in
            workspace.window?.close(); defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        return workspace
    }
    private func edit(_ editor: CommandComposerView, _ action: () -> Void) throws {
        let manager = try XCTUnwrap(editor.undoManager)
        manager.groupsByEvent = false; manager.beginUndoGrouping()
        action(); editor.breakUndoCoalescing(); manager.endUndoGrouping()
    }
    private func add(_ name: String, to window: SessionWindowController) throws -> SSHSession {
        window.open(ConnectionProfile(name: name, host: "example.invalid", username: "offline"), startImmediately: false)
        return try XCTUnwrap(window.selected)
    }
    func testTypingDeletionAndPasteUndoRedoNeverSubmit() throws {
        let window = try workspace(), editor = window.commandController.composer
        var submissions = 0; editor.onSubmit = { submissions += 1 }
        XCTAssertTrue(editor.allowsUndo)
        try edit(editor) { editor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        try edit(editor) { editor.deleteBackward(nil) }
        XCTAssertEqual(editor.string, "中")
        editor.undoManager?.undo(); XCTAssertEqual(editor.string, "中文")
        editor.undoManager?.redo(); XCTAssertEqual(editor.string, "中")
        let pasteboard = NSPasteboard.withUniqueName(); defer { pasteboard.releaseGlobally() }
        pasteboard.setString("粘贴🙂", forType: .string)
        try edit(editor) { XCTAssertTrue(editor.readSelection(from: pasteboard)) }
        XCTAssertEqual(editor.string, "中粘贴🙂")
        editor.undoManager?.undo(); XCTAssertEqual(editor.string, "中")
        editor.undoManager?.redo(); XCTAssertEqual(editor.string, "中粘贴🙂")
        XCTAssertEqual(submissions, 0)
    }
    func testIndependentWindowsAndProgrammaticReplacementHaveSeparateHistories() throws {
        let first = try workspace(), second = try workspace()
        let a = first.commandController.composer, b = second.commandController.composer
        try edit(a) { a.insertText("A", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        try edit(b) { b.insertText("B", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        XCTAssertFalse(a.undoManager === b.undoManager)
        a.undoManager?.undo(); XCTAssertEqual(a.string, ""); XCTAssertEqual(b.string, "B")
        a.replaceDraft(with: "新草稿🙂")
        XCTAssertEqual(a.selectedRange(), NSRange(location: (a.string as NSString).length, length: 0))
        XCTAssertFalse(try XCTUnwrap(a.undoManager).canUndo); XCTAssertFalse(try XCTUnwrap(a.undoManager).canRedo)
        b.undoManager?.undo(); XCTAssertTrue(b.string.isEmpty)
    }
    func testActiveTargetChangeClearsHistoryButPinnedTargetTabSwitchPreservesIt() throws {
        let window = try workspace(), a = try add("A", to: window), b = try add("B", to: window)
        let controller = window.commandController, editor = controller.composer
        window.select(a.id)
        try edit(editor) { editor.insertText("only-A", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        window.select(b.id)
        XCTAssertTrue(editor.string.isEmpty); XCTAssertFalse(try XCTUnwrap(editor.undoManager).canUndo)
        controller.setScope(.selectedSessions); controller.setSelectedSessions([a.id])
        try edit(editor) { editor.insertText("pinned-A", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        window.select(a.id); window.select(b.id)
        XCTAssertEqual(editor.string, "pinned-A"); XCTAssertTrue(try XCTUnwrap(editor.undoManager).canUndo)
        editor.undoManager?.undo(); XCTAssertTrue(editor.string.isEmpty)
        editor.undoManager?.redo(); XCTAssertEqual(editor.string, "pinned-A")
        controller.setSelectedSessions([b.id])
        XCTAssertTrue(editor.string.isEmpty); XCTAssertFalse(try XCTUnwrap(editor.undoManager).canRedo)
    }
}
