import Foundation
import XCTest
@testable import SessionCore

final class SFTPFileIconDescriptorTests: XCTestCase {
    private func entry(_ name: String, _ mode: UInt32 = 0o100644) -> SFTPEntry {
        SFTPEntry(name: name, attributes: SFTPAttributes(permissions: mode))
    }
    func testRemoteDirectoriesStayFoldersIncludingAppSuffix() {
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("Documents", 0o40755)), .folder)
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("Remote.app", 0o40755)), .folder)
    }
    func testRemoteTypesUseOnlyTheirFilenameExtension() {
        for (name, suffix) in [("disk.dmg", "dmg"), ("book.PDF", "pdf"), ("archive.tar.gz", "gz"), ("table.xlsx", "xlsx"), ("script.sh", "sh")] {
            XCTAssertEqual(SFTPFileIconDescriptor(entry: entry(name)), .filenameExtension(suffix))
        }
    }
    func testDotfilesAndMissingOrUnsafeExtensionsHaveGenericFallback() {
        for name in [".bashrc", "README", "file.", "file.中文", "file." + String(repeating: "a", count: 33)] {
            XCTAssertEqual(SFTPFileIconDescriptor(entry: entry(name)), .generic)
        }
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry(".config.json")), .filenameExtension("json"))
    }
    func testRemoteExecutableUsesPermissionBitsNotContents() {
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("program", 0o100755)), .executable)
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("program", 0o100644)), .generic)
    }
    func testLinksAndSpecialFilesNeverBecomeLocalPaths() {
        let local = URL(fileURLWithPath: "/unreadable", isDirectory: true)
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("link", 0o120777), localDirectory: local), .symbolicLink)
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("fifo", 0o10600), localDirectory: local), .generic)
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("device", 0o20600)), .generic)
    }
    func testLocalEntriesUseTheirOwnDirectory() {
        let local = URL(fileURLWithPath: "/tmp/local-icons", isDirectory: true)
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("测试.pdf"), localDirectory: local), .localFile("/tmp/local-icons/测试.pdf"))
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("Tool.app", 0o40755), localDirectory: local), .localFile("/tmp/local-icons/Tool.app"))
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("测试.pdf")), .filenameExtension("pdf"))
    }
    func testInvalidNamesCannotEscapeLocalDirectory() {
        for name in ["", ".", "..", "../private", "/etc/passwd", "bad\0name", String(repeating: "a", count: 256)] {
            XCTAssertEqual(SFTPFileIconDescriptor(entry: entry(name), localDirectory: URL(fileURLWithPath: "/tmp/local-icons")), .generic)
        }
    }
    func testNetworkURLNeverEnablesLocalIconLookup() {
        XCTAssertEqual(SFTPFileIconDescriptor(entry: entry("file.pdf"), localDirectory: URL(string: "https://example.invalid/")), .filenameExtension("pdf"))
    }
}
