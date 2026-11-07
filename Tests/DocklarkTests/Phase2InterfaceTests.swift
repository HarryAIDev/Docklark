import AppKit
import PDFKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class Phase2InterfaceTests: XCTestCase {
    private func endpoint() throws -> SFTPEndpoint {
        let generation = UUID()
        return try SFTPEndpoint(generation: generation, socketPath: "/tmp/docklark-" + generation.uuidString.replacingOccurrences(of: "-", with: "") + "/m", host: "preview.invalid", port: 22, username: "fixture")
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func testReadOnlyPreviewAndUTF16EditorPreserveRepresentation() throws {
        let text = "Chinese 中文\r\nnext\r\n"
        let data = Data([0xFF, 0xFE]) + (try XCTUnwrap(text.data(using: .utf16LittleEndian)))
        let path = SFTPRemotePath("/fixture.txt")
        let snapshot = SFTPTextSnapshot(path: path, attributes: .init(size: UInt64(data.count), permissions: 0o100600), data: data, atomicSave: true)
        var current = true
        let preview = SFTPFilePreviewController(endpoint: try endpoint(), path: path, initialSnapshot: snapshot, isCurrent: { current }, edit: {}, download: {})
        preview.present(); addTeardownBlock { @MainActor in preview.close() }
        let content = try XCTUnwrap(preview.window?.contentView)
        let editor = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextView }.first)
        XCTAssertEqual(editor.string, text); XCTAssertFalse(editor.isEditable)
        let editButton = try XCTUnwrap(descendants(content).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.Preview.Edit" })
        XCTAssertTrue(editButton.isEnabled)
        current = false; preview.checkValidity(); XCTAssertFalse(editButton.isEnabled)
        let window = SFTPTextEditorController(endpoint: try endpoint(), path: path, initialSnapshot: snapshot, isCurrent: { true })
        addTeardownBlock { @MainActor in window.close() }
        XCTAssertEqual(window.encoding.titleOfSelectedItem, "UTF-16 LE")
        XCTAssertEqual(window.text.string, text); XCTAssertFalse(window.hasUnsavedChanges)
    }
    func testImagePreviewDisplaysAnImageAndKeepsTextEditingDisabled() throws {
        let data = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l1sAAAAASUVORK5CYII="))
        let snapshot = SFTPTextSnapshot(path: .init("/pixel.png"), attributes: .init(size: UInt64(data.count), permissions: 0o100600), data: data, atomicSave: true)
        let preview = SFTPFilePreviewController(endpoint: try endpoint(), path: snapshot.path, initialSnapshot: snapshot, isCurrent: { true }, edit: {}, download: {})
        preview.present(); addTeardownBlock { @MainActor in preview.close() }
        let views = descendants(try XCTUnwrap(preview.window?.contentView))
        preview.window?.contentView?.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(views.compactMap { $0 as? NSImageView }.first { $0.image != nil })
        XCTAssertGreaterThan(image.bounds.height, 400)
        XCTAssertGreaterThan(image.bounds.width, 600)
        XCTAssertFalse(try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.Preview.Edit" }).isEnabled)
    }
    func testComposeControlsRemainAccessibleAtMinimumWindowSize() throws {
        _ = NSApplication.shared
        let suite = "Docklark.Compose.UI.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = try SSHSession(profile: ConnectionProfile(name: "fixture", host: "example.invalid", username: "fixture"))
        let controller = DockerComposeController(session: session, defaults: defaults)
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window), root = try XCTUnwrap(window.contentView)
        window.setContentSize(NSSize(width: 840, height: 560))
        root.layoutSubtreeIfNeeded()
        XCTAssertFalse(root.hasAmbiguousLayout)
        let up = try XCTUnwrap(descendants(root).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.Compose.up" })
        XCTAssertLessThan(up.bounds.width, 120)
        for control in descendants(root) where control is NSButton {
            guard !control.isHiddenOrHasHiddenAncestor, control.enclosingScrollView == nil else { continue }
            let rect = control.convert(control.bounds, to: root)
            XCTAssertGreaterThan(rect.width, 0)
            XCTAssertGreaterThanOrEqual(rect.minX, 0)
            XCTAssertLessThanOrEqual(rect.maxX, root.bounds.maxX)
        }
    }
    func testRemoteFileActionsTrackSelectionAndBusyState() throws {
        let pane = SFTPFilePane(remote: true, path: "/fixture", dragIdentity: UUID())
        pane.show(path: "/fixture", entries: [
            .init(name: "folder", attributes: .init(permissions: 0o40700)),
            .init(name: "file.txt", attributes: .init(permissions: 0o100600)),
            .init(name: "link", attributes: .init(permissions: 0o120777))
        ])
        func button(_ id: String) throws -> NSButton {
            try XCTUnwrap(descendants(pane).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == id })
        }
        let preview = try button("Docklark.SFTP.Preview"), copy = try button("Docklark.SFTP.CrossHost"), create = try button("Docklark.SFTP.NewFile")
        XCTAssertFalse(preview.isEnabled); XCTAssertFalse(copy.isEnabled); XCTAssertTrue(create.isEnabled)
        pane.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertFalse(preview.isEnabled); XCTAssertTrue(copy.isEnabled)
        pane.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertTrue(preview.isEnabled); XCTAssertTrue(copy.isEnabled)
        pane.table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        XCTAssertFalse(copy.isEnabled)
        pane.busy = true
        XCTAssertFalse(preview.isEnabled); XCTAssertFalse(copy.isEnabled); XCTAssertFalse(create.isEnabled)
    }
}
