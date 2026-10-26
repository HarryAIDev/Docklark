import AppKit
import SessionCore

@MainActor
final class OnboardingCoordinator {
    private(set) var draft: OnboardingDraft
    private(set) var settingsSaved = false
    private(set) var isFinishing = false
    private(set) var restartFailed = false
    private(set) var errorMessage: String?
    let activeLanguage: AppLanguage
    let state: OnboardingStateStore
    private let savePalette: (TerminalPalette, Localizer) -> Bool
    private let applyAppearance: (AppearanceSettings.Mode) -> Void
    private let restart: (@escaping (Error) -> Void) -> Void
    private let enterWorkspace: () -> Void
    var onChange: (() -> Void)?
    var requiresRestart: Bool { draft.language != activeLanguage }

    init(draft: OnboardingDraft, state: OnboardingStateStore, activeLanguage: AppLanguage = L10n.language,
         savePalette: @escaping (TerminalPalette, Localizer) -> Bool,
         applyAppearance: @escaping (AppearanceSettings.Mode) -> Void,
         restart: @escaping (@escaping (Error) -> Void) -> Void = { ApplicationRelaunch.shared.request(onFailure: $0) },
         enterWorkspace: @escaping () -> Void) {
        self.draft = draft; self.state = state; self.activeLanguage = activeLanguage
        self.savePalette = savePalette; self.applyAppearance = applyAppearance
        self.restart = restart; self.enterWorkspace = enterWorkspace
        state.save(draft)
    }
    func update(_ change: (inout OnboardingDraft) -> Void) {
        guard !settingsSaved, !isFinishing else { return }
        change(&draft); errorMessage = nil; state.save(draft); onChange?()
    }
    func selectAppearance(_ mode: AppearanceSettings.Mode) {
        guard !settingsSaved, !isFinishing else { return }
        applyAppearance(mode); update { $0.appearanceMode = mode.rawValue }
    }
    func customize(dark: Bool) {
        update { draft in
            if draft.customPalette == nil {
                draft.customPalette = draft.palette(dark: dark).copied(name: draft.localizer.text("onboarding.custom_name"))
            }
            draft.paletteID = draft.customPalette!.id
        }
    }
    func move(to step: OnboardingStep) { update { $0.step = step } }
    func finish() {
        guard !isFinishing, !settingsSaved else { return }
        isFinishing = true; errorMessage = nil
        if let custom = draft.customPalette, draft.paletteID == custom.id {
            do { try custom.validate(using: draft.localizer) }
            catch { fail(error.localizedDescription); return }
            guard savePalette(custom, draft.localizer) else { fail(draft.localizer.text("onboarding.save_failed")); return }
        }
        state.complete(draft); settingsSaved = true
        if requiresRestart { requestRestart() }
        else { enterWorkspace() }
    }
    func retryRestart() {
        guard settingsSaved, restartFailed, !isFinishing else { return }
        requestRestart()
    }
    private func requestRestart() {
        isFinishing = true; restartFailed = false; errorMessage = nil; onChange?()
        restart { [weak self] _ in
            guard let self else { return }
            self.isFinishing = false; self.restartFailed = true
            self.errorMessage = self.draft.localizer.text("onboarding.restart_failed"); self.onChange?()
        }
    }
    private func fail(_ text: String) { isFinishing = false; errorMessage = text; onChange?() }
}
