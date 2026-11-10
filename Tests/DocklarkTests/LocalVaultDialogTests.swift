import AppKit
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class LocalVaultDialogTests: XCTestCase {
    func testVaultLockClosesAISettingsAndClearsLoadedAPIKey() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AI-vault-lock-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        let settings = AISettingsController(store: store)
        settings.keyField.stringValue = "fixture-private-api-key"
        NotificationCenter.default.post(name: LocalVaultController.willLock, object: nil)
        XCTAssertTrue(settings.keyField.stringValue.isEmpty)
        XCTAssertFalse(settings.window?.isVisible == true)
    }
    func testVaultLockCancelsOAuthRefreshAndInvalidatesOldEpoch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AI-vault-refresh-lock-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIStore(directory: directory, vault: TestAIVault())
        let id = UUID(), epoch = UUID()
        let refresh = Task<GoogleOAuthToken, Error> { try await Task.sleep(for: .seconds(60)); throw CancellationError() }
        store.oauthEpochs[id] = epoch; store.oauthRefreshTasks[id] = refresh
        store.cancelCredentialWork()
        XCTAssertTrue(refresh.isCancelled); XCTAssertTrue(store.oauthRefreshTasks.isEmpty)
        XCTAssertNotEqual(store.oauthEpochs[id], epoch)
        do { _ = try await refresh.value; XCTFail() } catch is CancellationError {}
    }
    func testPasswordDialogsFitSecureFieldsWithoutReadingUserData() async throws {
        _ = NSApplication.shared
        for create in [true, false] {
            let (alert, password, confirmation) = LocalVaultController.makePasswordPrompt(create: create)
            alert.layout()
            let window = alert.window
            window.isReleasedWhenClosed = false; window.center(); window.makeKeyAndOrderFront(nil)
            defer { password.stringValue = ""; confirmation.stringValue = ""; window.close() }
            let content = try XCTUnwrap(window.contentView)
            content.layoutSubtreeIfNeeded()
            if create { XCTAssertEqual(password.frame.width, confirmation.frame.width, accuracy: 1) }
            for field in create ? [password, confirmation] : [password] {
                let rect = field.convert(field.bounds, to: content)
                XCTAssertGreaterThanOrEqual(rect.width, 290); XCTAssertGreaterThanOrEqual(rect.height, 18)
                XCTAssertTrue(content.bounds.contains(rect))
                XCTAssertTrue(field.stringValue.isEmpty)
            }
            if let output = ProcessInfo.processInfo.environment["DOCKLARK_VAULT_PREVIEW_DIR"] {
                let directory = URL(fileURLWithPath: output); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    window.appearance = NSAppearance(named: appearance)
                    try await Task.sleep(for: .milliseconds(150))
                    let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    process.arguments = ["-x", "-o", "-l", String(window.windowNumber), directory.appendingPathComponent("vault-\(create ? "create" : "unlock")-\(L10n.language.rawValue)-\(name).png").path]
                    try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
                }
            }
        }
    }
}
