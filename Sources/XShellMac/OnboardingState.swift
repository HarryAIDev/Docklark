import Foundation
import SessionCore

enum OnboardingStep: Int, Codable, CaseIterable {
    case language, appearance, terminal
}

struct OnboardingDraft: Codable, Equatable {
    var step: OnboardingStep = .language
    var languageCode = AppLanguage.english.rawValue
    var appearanceMode = "system"
    var paletteID = TerminalPalette.darkID
    var customPalette: TerminalPalette?
    var language: AppLanguage {
        get { AppLanguage(rawValue: languageCode) ?? .english }
        set { languageCode = newValue.rawValue }
    }
    var localizer: Localizer { Localizer(language: language) }

    func palette(dark: Bool) -> TerminalPalette {
        TerminalPalette.resolve(id: paletteID, custom: customPalette.map { [$0] } ?? [], darkInterface: dark)
    }
    func paletteName(using localizer: Localizer) -> String {
        paletteID == TerminalPalette.systemID ? localizer.text("common.match_appearance")
            : palette(dark: true).displayName(using: localizer)
    }
}

/// Only explicit application settings identify an upgrade. Locks, logs and AppKit's
/// window bookkeeping are also created on a first launch and must not bypass setup.
@MainActor
final class OnboardingStateStore {
    static let completedKey = "Docklark.Onboarding.CompletedVersion"
    static let draftKey = "Docklark.Onboarding.Draft"
    static let version = 1
    let defaults: UserDefaults
    private let domainName: String
    enum Route: Equatable { case workspace, onboarding(OnboardingDraft) }

    init(defaults: UserDefaults = .standard,
         domainName: String = Bundle.main.bundleIdentifier ?? ApplicationStartup.bundleIdentifier) {
        self.defaults = defaults; self.domainName = domainName
    }

    func route(catalogURL: URL) -> Route {
        if defaults.integer(forKey: Self.completedKey) >= Self.version { return .workspace }
        if defaults.object(forKey: Self.draftKey) != nil {
            var draft = defaults.data(forKey: Self.draftKey)
                .flatMap { try? JSONDecoder().decode(OnboardingDraft.self, from: $0) } ?? OnboardingDraft()
            draft.languageCode = draft.language.rawValue
            if !["system", "light", "dark"].contains(draft.appearanceMode) { draft.appearanceMode = "system" }
            if let custom = draft.customPalette,
               !custom.id.hasPrefix("custom.") || (try? custom.validate()) == nil { draft.customPalette = nil }
            let ids = TerminalPalette.builtIns.map(\.id) + [TerminalPalette.systemID] + (draft.customPalette.map { [$0.id] } ?? [])
            if !ids.contains(draft.paletteID) { draft.paletteID = TerminalPalette.darkID }
            return .onboarding(draft)
        }
        let keys = Set((defaults.persistentDomain(forName: domainName) ?? [:]).keys)
        let known: Set<String> = [AppLanguage.preferenceKey, "Docklark.Appearance", "Docklark.TerminalPaletteID",
            "Docklark.TerminalColorScheme", "Docklark.RecentConnections", "Docklark.WindowTransparencyEnabled",
            "Docklark.WindowOpacityPercent", "Docklark.WindowBlurEnabled", "Docklark.WindowBlurPercent",
            "Docklark.Search.MatchColor", "Docklark.Search.CurrentColor",
            "Docklark.Transfer.AutoClose", "Docklark.SFTP.MaxConcurrentFiles", "Docklark.Keyboard.KeypadMode",
            "Docklark.RuntimeLog.Verbosity", "Docklark.ResourceMonitor.IntervalSeconds", "Docklark.ResourceMonitor.Enabled"]
        let existing = !keys.isDisjoint(with: known) || keys.contains { $0.hasPrefix("Docklark.Row.") || $0.hasPrefix("Docklark.TabDisplay.") }
        if existing || FileManager.default.fileExists(atPath: catalogURL.path) { return .workspace }
        return .onboarding(OnboardingDraft())
    }

    func save(_ draft: OnboardingDraft) {
        if let data = try? JSONEncoder().encode(draft) { defaults.set(data, forKey: Self.draftKey) }
    }
    func complete(_ draft: OnboardingDraft) {
        defaults.set(draft.languageCode, forKey: AppLanguage.preferenceKey)
        defaults.set(draft.appearanceMode, forKey: "Docklark.Appearance")
        defaults.set(draft.paletteID, forKey: "Docklark.TerminalPaletteID")
        defaults.set(Self.version, forKey: Self.completedKey)
        defaults.removeObject(forKey: Self.draftKey)
    }
}
