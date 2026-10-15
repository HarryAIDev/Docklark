import Foundation

public enum AppLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    public static let preferenceKey = "Docklark.Language"
    /// Only a language code is inherited by authentication helpers; never a credential.
    public static let environmentKey = "DOCKLARK_UI_LANGUAGE"
    public var nativeName: String { self == .english ? "English" : "简体中文" }

    public static func resolve(defaults: UserDefaults = .standard,
                               environment: [String: String] = ProcessInfo.processInfo.environment) -> Self {
        environment[environmentKey].flatMap(Self.init(rawValue:))
            ?? defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .english
    }
}

/// Immutable, explicitly selected resources also work in portable tests and child processes.
public struct Localizer: Sendable {
    public let language: AppLanguage
    let values: [String: String]
    private let english: [String: String]

    public init(language: AppLanguage) {
        self.language = language
        english = Self.load(.english)
        values = language == .english ? english : Self.load(language)
    }

    init(language: AppLanguage, values: [String: String], english: [String: String]) {
        self.language = language; self.values = values; self.english = english
    }

    private static func load(_ language: AppLanguage) -> [String: String] {
        guard let url = Bundle.module.url(forResource: "Localizable", withExtension: "strings",
                                           subdirectory: nil, localization: language.rawValue),
              let data = try? Data(contentsOf: url),
              let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String] else { return [:] }
        return value
    }

    public func text(_ key: String, _ arguments: String...) -> String { format(key, arguments: arguments) }

    func format(_ key: String, arguments: [String]) -> String {
        let template = values[key] ?? english[key] ?? key
        guard !arguments.isEmpty else { return template }
        return String(format: template, locale: Locale(identifier: language == .english ? "en_US" : "zh_Hans_CN"),
                      arguments: arguments.map { $0 as CVarArg })
    }

    public func plural(_ key: String, count: Int, _ arguments: String...) -> String {
        format(key + (language == .english && count == 1 ? ".one" : ".other"), arguments: [String(count)] + arguments)
    }
}

public enum L10n {
    /// A launch snapshot: saving a preference never changes the running application's language.
    public static let language = AppLanguage.resolve()
    public static let current = Localizer(language: language)
    public static func text(_ key: String, _ arguments: String...) -> String { current.format(key, arguments: arguments) }
    public static func plural(_ key: String, count: Int, _ arguments: String...) -> String {
        current.format(key + (language == .english && count == 1 ? ".one" : ".other"), arguments: [String(count)] + arguments)
    }
}
