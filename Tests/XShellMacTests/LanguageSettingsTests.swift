import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class LanguageSettingsTests: XCTestCase {
    func testRestartPromptOffersImmediateAndManualRestart() {
        _ = NSApplication.shared
        let alert = LanguageSettings.makeRestartPrompt(L10n.text("language.updated"), L10n.text("language.next_launch"))
        XCTAssertEqual(alert.buttons.map(\.title), [L10n.text("language.restart_now"), L10n.text("language.restart_later")])
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["\r", "\u{1b}"])
    }

    func testRestartNowSavesLanguageBeforeRequestingRelaunch() {
        let suite = "Docklark.RestartNowTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var restarts = 0
        let settings = LanguageSettings(defaults: defaults, activeLanguage: .english, notify: { _, _ in true }, restart: {
            XCTAssertEqual(defaults.string(forKey: AppLanguage.preferenceKey), "zh-Hans")
            restarts += 1
        })
        settings.select(.simplifiedChinese)
        XCTAssertEqual(restarts, 1); XCTAssertEqual(settings.activeLanguage, .english)
        settings.select(.simplifiedChinese); XCTAssertEqual(restarts, 1)
        settings.select(.english); XCTAssertEqual(restarts, 1)
    }

    func testSelectionSavesForNextLaunchWithoutChangingActiveLanguage() throws {
        _ = NSApplication.shared
        let suite = "Docklark.LanguageSettingsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var notifications = 0, restarts = 0
        let settings = LanguageSettings(defaults: defaults, activeLanguage: .english,
            notify: { _, _ in notifications += 1; return false }, restart: { restarts += 1 })
        let menu = try XCTUnwrap(settings.makeMenuItem().submenu)
        XCTAssertEqual(menu.items.map(\.title), ["English", "简体中文"])
        XCTAssertEqual(menu.items.map(\.state), [.on, .off])
        XCTAssertEqual(restarts, 0)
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
        XCTAssertEqual(restarts, 0)
    }

    func testAuthenticationHelperInheritsCurrentLanguageNotPendingPreference() throws {
        let suite = "Docklark.HelperLanguageTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LanguageSettings(defaults: defaults, activeLanguage: L10n.language, notify: { _, _ in false })
        settings.select(L10n.language == .english ? .simplifiedChinese : .english)
        XCTAssertNotEqual(settings.selectedLanguage, settings.activeLanguage)
        let context = try SSHAskPassContext(profile: ConnectionProfile(name: "test", host: "example.test", username: "user"))
        defer { context.close() }
        XCTAssertTrue(context.environment.contains("\(AppLanguage.environmentKey)=\(L10n.language.rawValue)"))
        XCTAssertFalse(context.environment.contains { $0.hasPrefix("LANG=") || $0.hasPrefix("LC_") })
    }

    func testDefaultFolderPickerPreservesStoredPathAndUserInput() {
        _ = NSApplication.shared
        let editor = makeConnectionEditor(groups: ["默认", "生产/数据库"])
        defer { editor.window?.close() }
        XCTAssertEqual(editor.groupPicker.titleOfSelectedItem, L10n.text("folder.default"))
        XCTAssertEqual(editor.selectedGroupPath, "默认")
        XCTAssertTrue(editor.groupPicker.createFolder("自定义目录"))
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
            let editor = makeConnectionEditor(existing: ConnectionProfile(group: path), groups: ["默认", "Default"])
            XCTAssertEqual(editor.selectedGroupPath, path)
            editor.window?.close()
        }
    }
}
