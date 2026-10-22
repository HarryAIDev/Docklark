import AppKit
import SessionCore
import XCTest
@testable import XShellMac

extension XCTestCase {
    /// Editor tests never open the user's catalog, key library or login keychain.
    @MainActor
    func makeConnectionEditor(existing: ConnectionProfile? = nil, colors: TerminalColorSettings = .shared,
                              defaultGroup: String = "默认", groups: [String] = []) -> ConnectionEditorController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-editor-\(UUID())")
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        XCTAssertTrue(store.modify { $0.connectionFolders = groups })
        let editor = ConnectionEditorController(store: store, existing: existing, colors: colors, defaultGroup: defaultGroup,
            keyLibrary: SSHKeyLibrary(directory: directory.appendingPathComponent("Keys")))
        addTeardownBlock { @MainActor in
            editor.window?.close(); try? FileManager.default.removeItem(at: directory)
        }
        return editor
    }
}
