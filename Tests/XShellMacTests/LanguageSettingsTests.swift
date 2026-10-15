import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class LanguageSettingsTests: XCTestCase {
    func testSelectionSavesForNextLaunchWithoutChangingActiveLanguage() throws {
        _ = NSApplication.shared
        let suite = "Docklark.LanguageSettingsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var notifications = 0
        let settings = LanguageSettings(defaults: defaults, activeLanguage: .english, notify: { _, _ in notifications += 1 })
        let menu = try XCTUnwrap(settings.makeMenuItem().submenu)
        XCTAssertEqual(menu.items.map(\.title), ["English", "简体中文"])
        XCTAssertEqual(menu.items.map(\.state), [.on, .off])
        let selected = menu.items[1]
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(selected.action), to: selected.target, from: selected))
        XCTAssertEqual(settings.selectedLanguage, .simplifiedChinese)
        XCTAssertEqual(settings.activeLanguage, .english)
        XCTAssertEqual(menu.items.map(\.state), [.off, .on])
        XCTAssertEqual(notifications, 1)
        settings.select(.simplifiedChinese); XCTAssertEqual(notifications, 1)
        let nextLaunch = AppLanguage.resolve(defaults: defaults, environment: [:])
        XCTAssertEqual(nextLaunch, .simplifiedChinese)
        settings.select(.english)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(AppLanguage.resolve(defaults: defaults, environment: [:]), .english)
        XCTAssertEqual(menu.items.map(\.state), [.on, .off])
    }

    func testAuthenticationHelperInheritsCurrentLanguageNotPendingPreference() throws {
        let suite = "Docklark.HelperLanguageTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LanguageSettings(defaults: defaults, activeLanguage: L10n.language, notify: { _, _ in })
        settings.select(L10n.language == .english ? .simplifiedChinese : .english)
        XCTAssertNotEqual(settings.selectedLanguage, settings.activeLanguage)
        let context = try SSHAskPassContext(profile: ConnectionProfile(name: "test", host: "example.test", username: "user"))
        defer { context.close() }
        XCTAssertTrue(context.environment.contains("\(AppLanguage.environmentKey)=\(L10n.language.rawValue)"))
        XCTAssertFalse(context.environment.contains { $0.hasPrefix("LANG=") || $0.hasPrefix("LC_") })
    }

    func testDefaultFolderPickerPreservesStoredPathAndUserInput() {
        _ = NSApplication.shared
        let editor = ConnectionEditorController(groups: ["默认", "生产/数据库"])
        defer { editor.window?.close() }
        XCTAssertEqual(editor.groupField.stringValue, L10n.text("folder.default"))
        XCTAssertEqual(editor.selectedGroupPath, "默认")
        editor.groupField.stringValue = "自定义目录"
        XCTAssertEqual(editor.selectedGroupPath, "自定义目录")
    }

    func testLanguageMenuIsInstalledInTheDocklarkApplicationMenu() throws {
        _ = NSApplication.shared
        let oldMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = oldMenu }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let controller = WorkspaceMenuController(appearance: AppearanceSettings(), store: store, windows: { [] },
            newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        controller.installSystemMenu()
        let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
        let languages = try XCTUnwrap(appMenu.item(withTitle: L10n.text("language.menu"))?.submenu)
        XCTAssertEqual(languages.items.map(\.title), ["English", "简体中文"])
        XCTAssertEqual(NSApp.mainMenu?.items.dropFirst().map(\.title), WorkspaceMenuSection.allCases.map(\.title))
    }

    func testDefaultDisplayNameDoesNotChangeAnExistingCustomDefaultFolder() {
        _ = NSApplication.shared
        for path in ["默认", "Default"] {
            let editor = ConnectionEditorController(existing: ConnectionProfile(group: path), groups: ["默认", "Default"])
            XCTAssertEqual(editor.selectedGroupPath, path)
            editor.window?.close()
        }
    }
}
