import Foundation
import XCTest
@testable import SessionCore

final class LocalizationTests: XCTestCase {
    func testDefaultIsEnglishRegardlessOfSystemLanguageAndSavedChoicePersists() {
        let suite = "Docklark.LocalizationTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["zh-Hans"], forKey: "AppleLanguages")
        XCTAssertEqual(AppLanguage.resolve(defaults: defaults, environment: [:]), .english)
        defaults.set("unsupported", forKey: AppLanguage.preferenceKey)
        XCTAssertEqual(AppLanguage.resolve(defaults: defaults, environment: [:]), .english)
        defaults.set("zh-Hans", forKey: AppLanguage.preferenceKey)
        XCTAssertEqual(AppLanguage.resolve(defaults: defaults, environment: [:]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(defaults: defaults, environment: [AppLanguage.environmentKey: "en"]), .english)
        XCTAssertEqual(AppLanguage.resolve(defaults: defaults, environment: [AppLanguage.environmentKey: "invalid"]), .simplifiedChinese)
    }

    func testBothCatalogsAreCompleteAndHaveMatchingFormatArguments() throws {
        let en = Localizer(language: .english).values, zh = Localizer(language: .simplifiedChinese).values
        XCTAssertFalse(en.isEmpty); XCTAssertEqual(Set(en.keys), Set(zh.keys))
        let arguments = try NSRegularExpression(pattern: #"%[0-9]+\$@"#)
        func placeholders(_ value: String) -> [String] {
            arguments.matches(in: value, range: NSRange(value.startIndex..., in: value)).map {
                (value as NSString).substring(with: $0.range)
            }.sorted()
        }
        for (key, value) in en {
            XCTAssertFalse(value.isEmpty, key)
            XCTAssertFalse(try XCTUnwrap(zh[key]).isEmpty, key)
            XCTAssertEqual(placeholders(value), placeholders(zh[key]!), key)
            XCTAssertNil(value.range(of: #"[\p{Han}]"#, options: .regularExpression), key)
        }
    }

    func testProfessionalTermsAndExplicitLanguageSelection() {
        let en = Localizer(language: .english), zh = Localizer(language: .simplifiedChinese)
        XCTAssertEqual(en.text("common.quick_connect"), "Quick Connect")
        XCTAssertEqual(en.text("common.connection_manager"), "Connection Manager")
        XCTAssertEqual(en.text("workspace_menu_definition.split_vertically"), "Split Vertically")
        XCTAssertEqual(zh.text("workspace_menu_definition.split_vertically"), "垂直分割（左右）")
        XCTAssertEqual(en.text("catalog.send_without_enter"), "Send Without Enter")
        XCTAssertEqual(en.text("catalog.send_execute"), "Send & Execute")
        XCTAssertEqual(en.text("language.menu"), "Language")
        XCTAssertEqual(zh.text("language.menu"), "语言")
    }

    func testEnglishFallbackAndArgumentsDoNotTranslateUserData() {
        let localizer = Localizer(language: .simplifiedChinese, values: [:], english: ["test": "Host %2$@: %1$@ (100%%)"])
        XCTAssertEqual(localizer.text("test", "中文路径/%s", "生产主机"), "Host 生产主机: 中文路径/%s (100%)")
    }

    func testCountsUseEnglishSingularAndPlural() {
        let en = Localizer(language: .english), zh = Localizer(language: .simplifiedChinese)
        XCTAssertEqual(en.plural("sftp_file_pane.items", count: 1), "1 item")
        XCTAssertEqual(en.plural("sftp_file_pane.items", count: 2), "2 items")
        XCTAssertEqual(en.plural("resource_monitor_bar.seconds", count: 1), "1 second")
        XCTAssertEqual(zh.plural("sftp_file_pane.items", count: 1), "1 项")
        XCTAssertEqual(zh.plural("sftp_file_pane.items", count: 2), "2 项")
    }

    func testLocalizationDoesNotChangeCatalogIdentitiesOrCustomNames() throws {
        let profile = ConnectionProfile(name: "生产主机", host: "example.test", username: "user")
        XCTAssertEqual(profile.group, "默认")
        var catalog = Catalog(); catalog.connections = [profile]
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(catalog)
        _ = ConnectionFolder.displayPath(profile.group)
        _ = TerminalPalette.builtIns.map(\.displayName)
        XCTAssertEqual(try encoder.encode(catalog), before)
        XCTAssertEqual(TerminalPalette.builtIns[0].name, "经典黑底")
        let custom = TerminalPalette.builtIns[0].copied(name: "我的配色")
        XCTAssertEqual(custom.displayName, "我的配色")
        XCTAssertTrue(SSHPasswordPolicy.isPasswordPrompt("密码：", username: "user", host: "host"))
    }
}
