import AppKit
import SessionCore
import UniformTypeIdentifiers
import XCTest
@testable import XShellMac

final class SFTPFileIconTests: XCTestCase {
    @MainActor
    func testLocalIconUsesExactFileAndCacheResetsOnRefresh() {
        _ = NSApplication.shared
        let expected = NSImage(size: NSSize(width: 32, height: 32))
        var paths: [String] = []
        let provider = SFTPFileIconProvider(fileIcon: { paths.append($0); return expected }, typeIcon: { _ in
            XCTFail("Local ordinary files should use their native icon"); return expected
        })
        let descriptor = SFTPFileIconDescriptor.localFile("/tmp/local-icons/Document.pdf")
        XCTAssertTrue(provider.image(for: descriptor) === expected)
        XCTAssertTrue(provider.image(for: descriptor) === expected)
        XCTAssertEqual(paths, ["/tmp/local-icons/Document.pdf"])
        provider.reset(); _ = provider.image(for: descriptor)
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(expected.size, NSSize(width: 32, height: 32))
    }
    @MainActor
    func testRemoteAndLinkIconsNeverRequestLocalFileLookup() {
        _ = NSApplication.shared
        let expected = NSImage(size: NSSize(width: 16, height: 16))
        var types: [UTType] = []
        let provider = SFTPFileIconProvider(fileIcon: { _ in
            XCTFail("Remote entries must never be interpreted as local paths"); return expected
        }, typeIcon: { types.append($0); return expected })
        for descriptor: SFTPFileIconDescriptor in [.folder, .symbolicLink, .executable, .generic,
                                                    .filenameExtension("pdf"), .filenameExtension("dmg")] {
            XCTAssertTrue(provider.image(for: descriptor) === expected)
        }
        XCTAssertEqual(types.count, 6)
        XCTAssertEqual(types.first, .folder)
        XCTAssertEqual(types[4], UTType(filenameExtension: "pdf"))
    }
    @MainActor
    func testUnknownExtensionStillReturnsAnIcon() {
        _ = NSApplication.shared
        let provider = SFTPFileIconProvider()
        let icon = provider.image(for: .filenameExtension("docklarkunknownextension"))
        XCTAssertGreaterThan(icon.size.width, 0)
    }
    @MainActor
    func testReusedNameCellReplacesBothImageAndLabel() {
        _ = NSApplication.shared
        let cell = SFTPFileNameCell(frame: NSRect(x: 0, y: 0, width: 230, height: 25))
        let folder = NSImage(size: NSSize(width: 32, height: 32)), file = NSImage(size: NSSize(width: 16, height: 16))
        cell.configure(name: "Folder", image: folder)
        XCTAssertTrue(cell.imageView?.image === folder)
        cell.configure(name: "文件\n.pdf", image: file)
        XCTAssertTrue(cell.imageView?.image === file)
        XCTAssertEqual(cell.textField?.stringValue, SFTPPath.display("文件\n.pdf"))
        XCTAssertEqual(cell.toolTip, cell.textField?.stringValue)
        XCTAssertEqual(cell.identifier, SFTPFileNameCell.reuseIdentifier)
    }
    @MainActor
    func testIconStaysBeforeNameInNarrowColumn() throws {
        _ = NSApplication.shared
        let cell = SFTPFileNameCell(frame: NSRect(x: 0, y: 0, width: 130, height: 25))
        cell.configure(name: "very-long-filename-that-needs-truncation.tar.gz", image: NSImage(size: NSSize(width: 32, height: 32)))
        cell.layoutSubtreeIfNeeded()
        let icon = try XCTUnwrap(cell.imageView), name = try XCTUnwrap(cell.textField)
        XCTAssertEqual(icon.frame.width, 16, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(name.frame.minX, icon.frame.maxX)
        XCTAssertLessThanOrEqual(name.frame.maxX, cell.bounds.maxX)
        XCTAssertEqual(name.lineBreakMode, .byTruncatingMiddle)
    }
    @MainActor
    func testBothFilePanesUseIconsWithoutChangingColumnsOrSelection() throws {
        _ = NSApplication.shared
        for remote in [false, true] {
            let pane = SFTPFilePane(remote: remote, path: remote ? "/remote" : "/tmp/local-icons", dragIdentity: UUID())
            pane.show(path: pane.directory, entries: [
                SFTPEntry(name: "Folder", attributes: SFTPAttributes(permissions: 0o40755)),
                SFTPEntry(name: "report.pdf", attributes: SFTPAttributes(size: 42, permissions: 0o100644))
            ])
            XCTAssertEqual(pane.table.tableColumns.map(\.identifier.rawValue), ["name", "size", "kind", "date"])
            let cell = try XCTUnwrap(pane.tableView(pane.table, viewFor: pane.table.tableColumns[0], row: 0) as? SFTPFileNameCell)
            XCTAssertNotNil(cell.imageView?.image); XCTAssertEqual(cell.textField?.stringValue, "Folder")
            pane.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            XCTAssertEqual(pane.selectedEntries.map(\.name), ["report.pdf"])
            XCTAssertNotNil(pane.tableView(pane.table, viewFor: pane.table.tableColumns[1], row: 1) as? NSTextField)
        }
    }
}
