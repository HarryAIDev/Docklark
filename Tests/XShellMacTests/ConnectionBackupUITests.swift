import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ConnectionBackupUITests: XCTestCase {
    func testExportCheckboxDefaultsOffAndTogglesFormatAndValidation() throws {
        _ = NSApplication.shared
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Docklark-connections.json"
        let options = ConnectionExportOptions(panel: panel, selectedCount: 3)
        XCTAssertFalse(options.isEncrypted)
        XCTAssertTrue(panel.message.contains("3"))
        XCTAssertNoThrow(try options.validatePassphrase())
        options.includePasswords.state = .on; options.changed()
        XCTAssertEqual(panel.nameFieldStringValue, "Docklark-connections.docklark")
        XCTAssertThrowsError(try options.validatePassphrase())
        XCTAssertTrue(options.responds(to: NSSelectorFromString("panel:validateURL:error:")))
        XCTAssertThrowsError(try options.panel(panel, validate: URL(fileURLWithPath: "/tmp/fixture.docklark")))
        options.passphrase.stringValue = "caf\u{00e9}"
        options.confirmation.stringValue = "cafe\u{0301}"
        XCTAssertThrowsError(try options.validatePassphrase())
        options.passphrase.stringValue = " fixture 密码 "
        options.confirmation.stringValue = "fixture 密码"
        XCTAssertThrowsError(try options.validatePassphrase())
        options.confirmation.stringValue = " fixture 密码 "
        XCTAssertNoThrow(try options.validatePassphrase())
        options.includePasswords.state = .off; options.changed()
        XCTAssertTrue(options.passphrase.stringValue.isEmpty); XCTAssertTrue(options.confirmation.stringValue.isEmpty)
        XCTAssertEqual(panel.nameFieldStringValue, "Docklark-connections.json")
        let nextPanel = NSSavePanel()
        XCTAssertFalse(ConnectionExportOptions(panel: nextPanel, selectedCount: 0).isEncrypted)
        XCTAssertTrue(nextPanel.message.contains(L10n.text("connection_backup.export_all")))
    }
    func testExportAccessoryFitsBothLanguagesAndAppearances() async throws {
        _ = NSApplication.shared
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Docklark-connections.json"
        let options = ConnectionExportOptions(panel: panel, selectedCount: 9)
        options.includePasswords.state = .on; options.changed()
        panel.accessoryView = nil
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 550, height: 206),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L10n.text("common.export"); window.isReleasedWhenClosed = false
        defer { options.clearSecrets(); window.close() }
        let root = try XCTUnwrap(window.contentView)
        root.addSubview(options.view)
        NSLayoutConstraint.activate([
            options.view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            options.view.topAnchor.constraint(equalTo: root.topAnchor, constant: 20)
        ])
        window.center(); window.makeKeyAndOrderFront(nil); root.layoutSubtreeIfNeeded()
        for field in [options.includePasswords, options.passphrase, options.confirmation] {
            let bounds = field.convert(field.bounds, to: options.view)
            XCTAssertGreaterThan(bounds.width, 100)
            XCTAssertGreaterThanOrEqual(bounds.height, 16)
            XCTAssertTrue(options.view.bounds.insetBy(dx: -1, dy: -1).contains(bounds), "\(bounds)")
        }
        if let output = ProcessInfo.processInfo.environment["DOCKLARK_BACKUP_PREVIEW_DIR"] {
            let directory = URL(fileURLWithPath: output, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance); root.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(150))
                let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l", String(window.windowNumber),
                    directory.appendingPathComponent("export-passwords-\(L10n.language.rawValue)-\(name).png").path]
                try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
            }
        }
    }
    func testNativeSavePanelPreview() async throws {
        guard let output = ProcessInfo.processInfo.environment["DOCKLARK_BACKUP_NATIVE_PREVIEW_DIR"] else {
            throw XCTSkip("Opt-in native save panel preview; no files are exported.")
        }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Docklark-connections.json"; panel.directoryURL = directory
        let options = ConnectionExportOptions(panel: panel, selectedCount: 9)
        defer { options.clearSecrets(); panel.cancel(nil) }
        panel.begin { _ in }
        try await Task.sleep(for: .milliseconds(300))
        options.includePasswords.state = .on; options.changed()
        try await Task.sleep(for: .milliseconds(300))
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            panel.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(200))
            let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(panel.windowNumber),
                directory.appendingPathComponent("save-panel-\(L10n.language.rawValue)-\(name).png").path]
            try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
        }
    }
}
