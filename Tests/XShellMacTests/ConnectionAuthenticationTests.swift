import AppKit
import CSafeFiles
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
private final class FakePasswords: PasswordVault {
    var values: [String: String] = [:]
    var writes = 0
    var reads = 0
    var failSaving = false
    func password(account: String) throws -> String? { reads += 1; return values[account] }
    func save(_ password: String, account: String) throws {
        if failSaving { throw ConfigurationError("测试钥匙串拒绝访问") }
        values[account] = password; writes += 1
    }
    func remove(account: String) throws { values.removeValue(forKey: account); writes += 1 }
}

@MainActor
final class ConnectionAuthenticationTests: XCTestCase {
    func testRepeatedEditorsKeepEveryRowAtTheSamePosition() async throws {
        _ = NSApplication.shared
        var baselines: [Int: [NSRect]] = [:]
        for iteration in 0..<8 {
            let editor = makeConnectionEditor()
            let window = try XCTUnwrap(editor.window), root = try XCTUnwrap(window.contentView)
            window.appearance = NSAppearance(named: iteration.isMultiple(of: 2) ? .aqua : .darkAqua)
            window.makeKeyAndOrderFront(nil)
            XCTAssertEqual(editor.formRows.count, 11)
            for category in 0..<3 {
                editor.categoryTabs.selectTabViewItem(at: category)
                root.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)); root.layoutSubtreeIfNeeded()
                let page = try XCTUnwrap(editor.categoryTabs.selectedTabViewItem?.view)
                let rows = editor.formRows.filter { $0.superview === page && !$0.isHidden }
                XCTAssertFalse(rows.isEmpty)
                let frames = rows.map(\.frame)
                if let baseline = baselines[category] { XCTAssertEqual(frames, baseline) } else { baselines[category] = frames }
                for (index, row) in rows.enumerated() {
                    XCTAssertFalse(row.hasAmbiguousLayout)
                    XCTAssertEqual(row.frame.height, 28, accuracy: 0.1)
                    XCTAssertGreaterThan(row.bounds.width, 600)
                    if index > 0 { XCTAssertGreaterThanOrEqual(abs(row.frame.midY - frames[index - 1].midY), 36) }
                }
            }
            editor.categoryTabs.selectTabViewItem(at: 1)
            for method in ConnectionEditorController.authenticationMethods.indices {
                editor.authenticationPicker.selectItem(at: method); editor.authenticationChanged(); root.layoutSubtreeIfNeeded()
                XCTAssertEqual(editor.passwordField.isEnabled, ConnectionEditorController.authenticationMethods[method] == .password)
                XCTAssertEqual(editor.keyPicker.isEnabled, ConnectionEditorController.authenticationMethods[method] == .privateKey)
                XCTAssertEqual(editor.passwordField.isHiddenOrHasHiddenAncestor, ConnectionEditorController.authenticationMethods[method] != .password)
                XCTAssertEqual(editor.keyPicker.isHiddenOrHasHiddenAncestor, ConnectionEditorController.authenticationMethods[method] != .privateKey)
            }
            if iteration < 2 {
                editor.authenticationPicker.selectItem(at: 0); editor.authenticationChanged()
                try capture(root, filename: iteration == 0 ? "connection-light.png" : "connection-dark.png")
            }
            window.close()
        }
    }
    func testLegacyKeyProfileOpensWithKeyModeAndNoPassword() async throws {
        _ = NSApplication.shared
        let profile = ConnectionProfile(name: "旧连接", host: "server.example", username: "tester", identityFile: "/tmp/test key")
        let editor = makeConnectionEditor(existing: profile)
        defer { editor.window?.close() }
        XCTAssertEqual(editor.keyPicker.selectedPath, profile.identityFile)
        XCTAssertTrue(editor.keyPicker.isEnabled)
        XCTAssertFalse(editor.passwordField.isEnabled)
        XCTAssertEqual(editor.passwordField.stringValue, "")
    }
    func testExplicitInteractiveProfileOffersOnlyPasswordAndKeyWithoutMutatingOriginal() throws {
        _ = NSApplication.shared
        let profile = ConnectionProfile(name: "旧交互连接", host: "server.example", username: "tester", authentication: .interactive)
        let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(decoded.authenticationMethod, .interactive)
        let editor = makeConnectionEditor(existing: decoded)
        defer { editor.window?.close() }
        XCTAssertEqual(editor.authenticationPicker.itemTitles, [L10n.text("common.password"), L10n.text("common.private_key")])
        XCTAssertEqual(editor.authenticationPicker.titleOfSelectedItem, L10n.text("common.password"))
        XCTAssertTrue(editor.passwordField.isEnabled)
        XCTAssertFalse(editor.keyPicker.isEnabled)
        XCTAssertEqual(editor.passwordField.placeholderString, L10n.text("connection_editor_controller.enter_ssh_login_password"))
        XCTAssertNil(editor.result)
        XCTAssertEqual(decoded.authentication, .interactive)
    }
    func testExplicitInteractiveProfileWithIdentitySelectsPrivateKey() throws {
        _ = NSApplication.shared
        let profile = ConnectionProfile(name: "旧交互密钥", host: "server.example", username: "tester",
                                        identityFile: "/tmp/test-key", authentication: .interactive)
        let editor = makeConnectionEditor(existing: profile)
        defer { editor.window?.close() }
        XCTAssertEqual(editor.authenticationPicker.itemTitles, [L10n.text("common.password"), L10n.text("common.private_key")])
        XCTAssertEqual(editor.authenticationPicker.titleOfSelectedItem, L10n.text("common.private_key"))
        XCTAssertTrue(editor.keyPicker.isEnabled)
        XCTAssertFalse(editor.passwordField.isEnabled)
        XCTAssertEqual(editor.keyPicker.selectedPath, profile.identityFile)
    }
    func testLegacyMissingAuthenticationRemainsReadableButEditorUsesPassword() throws {
        _ = NSApplication.shared
        let profile = ConnectionProfile(name: "无认证字段", host: "server.example", username: "tester")
        let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertNil(decoded.authentication)
        XCTAssertEqual(decoded.authenticationMethod, .interactive)
        let editor = makeConnectionEditor(existing: decoded)
        defer { editor.window?.close() }
        XCTAssertEqual(editor.authenticationPicker.itemTitles, [L10n.text("common.password"), L10n.text("common.private_key")])
        XCTAssertEqual(editor.authenticationPicker.titleOfSelectedItem, L10n.text("common.password"))
        XCTAssertTrue(editor.passwordField.stringValue.isEmpty)
        XCTAssertNil(editor.result)
    }
    func testSavePasswordUsesVaultNotCatalogAndBlankEditRetainsIt() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let vault = FakePasswords(), profile = passwordProfile()
        let store = makeStore(directory, vault: vault)
        let secret = " Test-$'特殊🙂 "
        let saved1 = await store.upsert(ConnectionEdit(profile: profile, password: secret))
        XCTAssertTrue(saved1)
        XCTAssertEqual(vault.values[profile.credentialAccount], secret)
        let data = try Data(contentsOf: store.file.url)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let connections = try XCTUnwrap(json["connections"] as? [[String: Any]])
        XCTAssertNil(connections.first?["password"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(secret))
        var edited = profile; edited.name = "重命名"
        let saved2 = await store.upsert(ConnectionEdit(profile: edited, password: nil))
        XCTAssertTrue(saved2)
        XCTAssertEqual(vault.values[profile.credentialAccount], secret)
        XCTAssertEqual(try store.file.load().connections.first?.name, "重命名")
    }
    func testVaultFailureDoesNotCreateCatalog() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let vault = FakePasswords(); vault.failSaving = true
        let store = makeStore(directory, vault: vault)
        let saved3 = await store.upsert(ConnectionEdit(profile: passwordProfile(), password: "example"))
        XCTAssertFalse(saved3)
        XCTAssertTrue(store.value.connections.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.file.url.path))
    }
    func testFileFailureRollsBackPasswordAndDoesNotChangeProfile() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let vault = FakePasswords(), profile = passwordProfile()
        let store = makeStore(directory, vault: vault)
        let saved4 = await store.upsert(ConnectionEdit(profile: profile, password: "original"))
        XCTAssertTrue(saved4)
        let backup = directory.appendingPathComponent("before.json")
        try FileManager.default.moveItem(at: store.file.url, to: backup)
        try FileManager.default.createDirectory(at: store.file.url, withIntermediateDirectories: false)
        var edit = profile; edit.name = "不能保存"
        let saved5 = await store.upsert(ConnectionEdit(profile: edit, password: "replacement"))
        XCTAssertFalse(saved5)
        XCTAssertEqual(vault.values[profile.credentialAccount], "original")
        XCTAssertEqual(store.value.connections, [profile])
        XCTAssertEqual(try CatalogFile(url: backup).load().connections, [profile])
    }
    func testChangingEndpointRequiresFreshPasswordAndDeletesOnlyOldCredential() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let vault = FakePasswords(), profile = passwordProfile()
        let store = makeStore(directory, vault: vault)
        let saved6 = await store.upsert(ConnectionEdit(profile: profile, password: "first"))
        XCTAssertTrue(saved6)
        var edit = profile; edit.host = "second.example"
        let saved7 = await store.upsert(ConnectionEdit(profile: edit, password: nil))
        XCTAssertFalse(saved7)
        XCTAssertEqual(vault.values[profile.credentialAccount], "first")
        let saved8 = await store.upsert(ConnectionEdit(profile: edit, password: "second"))
        XCTAssertTrue(saved8)
        XCTAssertNil(vault.values[profile.credentialAccount])
        XCTAssertEqual(vault.values[edit.credentialAccount], "second")
        XCTAssertEqual(store.value.connections, [edit])
    }
    func testFailedEndpointChangeRemovesNewSecretButKeepsOldOne() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let vault = FakePasswords(), profile = passwordProfile()
        let store = makeStore(directory, vault: vault)
        let saved9 = await store.upsert(ConnectionEdit(profile: profile, password: "original"))
        XCTAssertTrue(saved9)
        try FileManager.default.moveItem(at: store.file.url, to: directory.appendingPathComponent("before.json"))
        try FileManager.default.createDirectory(at: store.file.url, withIntermediateDirectories: false)
        var edit = profile; edit.port = 2222
        let saved10 = await store.upsert(ConnectionEdit(profile: edit, password: "new-endpoint"))
        XCTAssertFalse(saved10)
        XCTAssertNil(vault.values[edit.credentialAccount])
        XCTAssertEqual(vault.values[profile.credentialAccount], "original")
        XCTAssertEqual(store.value.connections, [profile])
    }
    func testDuplicateDoesNotCopySecretAndDeletionCleansOnlyItsCredential() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let vault = FakePasswords(), profile = passwordProfile()
        let store = makeStore(directory, vault: vault)
        let saved11 = await store.upsert(ConnectionEdit(profile: profile, password: "original"))
        XCTAssertTrue(saved11)
        var copy = profile; copy.id = UUID(); copy.name = "副本"
        XCTAssertTrue(store.upsert(copy))
        XCTAssertNil(vault.values[copy.credentialAccount])
        let removed1 = await store.modifyConnections { $0.connections.removeAll { $0.id == copy.id } }
        XCTAssertTrue(removed1)
        XCTAssertEqual(vault.values[profile.credentialAccount], "original")
        let removed2 = await store.modifyConnections { $0.connections.removeAll() }
        XCTAssertTrue(removed2)
        XCTAssertNil(vault.values[profile.credentialAccount])
    }
    func testSwitchingToKeyAuthenticationRemovesSavedPassword() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let vault = FakePasswords(), profile = passwordProfile()
        let store = makeStore(directory, vault: vault)
        let saved12 = await store.upsert(ConnectionEdit(profile: profile, password: "original"))
        XCTAssertTrue(saved12)
        var edit = profile; edit.authentication = .privateKey; edit.identityFile = "/tmp/test-key"
        let saved13 = await store.upsert(ConnectionEdit(profile: edit, password: nil))
        XCTAssertTrue(saved13)
        XCTAssertTrue(vault.values.isEmpty)
    }
    func testReadOnlyCatalogNeverTouchesVault() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        try Data("invalid json".utf8).write(to: directory.appendingPathComponent("catalog.json"))
        let vault = FakePasswords(), store = makeStore(directory, vault: vault)
        XCTAssertNotNil(store.loadError)
        let saved14 = await store.upsert(ConnectionEdit(profile: passwordProfile(), password: "example"))
        XCTAssertFalse(saved14)
        XCTAssertEqual(vault.reads, 0); XCTAssertEqual(vault.writes, 0)
        XCTAssertEqual(try String(contentsOf: store.file.url, encoding: .utf8), "invalid json")
    }
    func testSecondStoreDistinguishesLockContentionFromCorruptData() async throws {
        let directory = try temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let vault = FakePasswords(), first = makeStore(directory, vault: vault)
        let second = makeStore(directory, vault: vault)
        defer { withExtendedLifetime(first) {} }
        XCTAssertTrue(second.lockedByAnotherInstance)
        let saved15 = await second.upsert(ConnectionEdit(profile: passwordProfile(), password: "example"))
        XCTAssertFalse(saved15)
        XCTAssertEqual(vault.writes, 0)
    }
    func testInstallerDetectionDoesNotBlockOrdinaryExternalDiskInstalls() async throws {
        XCTAssertTrue(ApplicationStartup.isInstallerCopy(URL(fileURLWithPath: "/Volumes/Docklark/Docklark.app"), readOnlyVolume: true))
        XCTAssertFalse(ApplicationStartup.isInstallerCopy(URL(fileURLWithPath: "/Volumes/External/Apps/Docklark.app"), readOnlyVolume: false))
        XCTAssertFalse(ApplicationStartup.isInstallerCopy(URL(fileURLWithPath: "/Applications/Docklark.app")))
        XCTAssertTrue(ApplicationStartup.isInstallerCopy(URL(fileURLWithPath: "/private/var/test/AppTranslocation/uuid/d/Docklark.app")))
    }
    func testHelperCannotBeUsedDirectlyToReadKeychain() async throws {
        XCTAssertEqual(xs_is_ssh_askpass_child(ProcessInfo.processInfo.processIdentifier, "/usr/bin/true"), 0)
        XCTAssertEqual(xs_is_ssh_askpass_child(0, "/usr/bin/true"), 0)
        XCTAssertEqual(SSHAskPass.run(), 1) // No authenticated ssh parent; must return before any UI or keychain read.
    }
    private func passwordProfile() -> ConnectionProfile {
        ConnectionProfile(name: "测试服务器", host: "server.example", username: "tester", authentication: .password)
    }
    private func temporary() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
    private func makeStore(_ directory: URL, vault: FakePasswords) -> CatalogStore {
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"), passwords: vault)
        store.reportError = { _, _ in }
        return store
    }
    private func capture(_ view: NSView, filename: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(filename))
    }
}
