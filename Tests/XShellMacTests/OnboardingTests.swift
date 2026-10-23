import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import XShellMac

@MainActor
final class OnboardingTests: XCTestCase {
    private func fixture() throws -> (OnboardingStateStore, CatalogStore) {
        _ = NSApplication.shared
        let domain = "Docklark.OnboardingTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        return (OnboardingStateStore(defaults: defaults, domainName: domain), store)
    }
    private func coordinator(_ state: OnboardingStateStore, draft: OnboardingDraft = OnboardingDraft(),
                             active: AppLanguage = .english) -> OnboardingCoordinator {
        OnboardingCoordinator(draft: draft, state: state, activeLanguage: active,
            savePalette: { _, _ in true }, applyAppearance: { _ in }, restart: { _ in }, enterWorkspace: {})
    }
    private func controller(_ coordinator: OnboardingCoordinator, thumbnails: Bool = false) -> OnboardingWindowController {
        let ui = OnboardingWindowController(coordinator: coordinator, installsMenu: false, generatesThumbnails: thumbnails)
        ui.onQuit = {}; ui.showWindow(nil)
        addTeardownBlock { @MainActor in ui.dismissAfterCompletion() }
        return ui
    }
    func testFirstLaunchIgnoresSystemLanguageRegisteredDefaultsAndLockFiles() throws {
        let (state, catalog) = try fixture()
        let registered = state.defaults.volatileDomain(forName: UserDefaults.registrationDomain)
        defer { state.defaults.setVolatileDomain(registered, forName: UserDefaults.registrationDomain) }
        state.defaults.set(["zh-Hans"], forKey: "AppleLanguages")
        state.defaults.set("window frame", forKey: "NSWindow Frame test")
        state.defaults.register(defaults: ["Docklark.Appearance": "dark"])
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .onboarding(OnboardingDraft()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: catalog.file.url.deletingLastPathComponent().appendingPathComponent("catalog.lock").path))
    }
    func testExistingCatalogIncludingCorruptFileAndKnownPreferencesBypass() throws {
        let (state, catalog) = try fixture()
        try Data("broken legacy catalog".utf8).write(to: catalog.file.url)
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .workspace)
        try FileManager.default.removeItem(at: catalog.file.url)
        state.defaults.set(false, forKey: "Docklark.ResourceMonitor.Enabled")
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .workspace)
    }
    func testUnfinishedDraftTakesPriorityOverPartiallySavedSettingsAndResumes() throws {
        let (state, catalog) = try fixture()
        var draft = OnboardingDraft(); draft.language = .simplifiedChinese; draft.step = .terminal
        draft.appearanceMode = "dark"
        draft.customPalette = TerminalPalette.builtIns[0].copied(name: "自定义名称")
        draft.paletteID = draft.customPalette!.id; state.save(draft)
        state.defaults.set("light", forKey: "Docklark.Appearance")
        XCTAssertTrue(catalog.modify { $0.terminalPalettes = [draft.customPalette!] })
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .onboarding(draft))
        state.complete(draft)
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .workspace)
        XCTAssertNil(state.defaults.data(forKey: OnboardingStateStore.draftKey))
        XCTAssertEqual(state.defaults.string(forKey: AppLanguage.preferenceKey), "zh-Hans")
    }
    func testDamagedDraftRestartsSetupInsteadOfBypassingAndInvalidPaletteIsSanitized() throws {
        let (state, catalog) = try fixture()
        state.defaults.set(Data("bad".utf8), forKey: OnboardingStateStore.draftKey)
        state.defaults.set("dark", forKey: "Docklark.Appearance")
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .onboarding(OnboardingDraft()))
        var draft = OnboardingDraft(); draft.appearanceMode = "unknown"; draft.languageCode = "unknown"
        draft.customPalette = TerminalPalette.builtIns[0].copied(name: "bad")
        draft.customPalette?.ansi = []; draft.paletteID = draft.customPalette!.id; state.save(draft)
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .onboarding(OnboardingDraft()))
    }
    func testLanguageIsImmediateWithinWizardWithoutChangingLaunchLanguageOrFormalPreferences() throws {
        let (state, _) = try fixture(), launchLanguage = L10n.language
        let model = coordinator(state), ui = controller(model)
        XCTAssertEqual(ui.heading.stringValue, "Welcome to Docklark")
        ui.selectLanguage(.simplifiedChinese)
        XCTAssertEqual(ui.heading.stringValue, "欢迎使用 Docklark")
        XCTAssertEqual(ui.nextButton.title, "继续")
        ui.advance(); XCTAssertEqual(ui.cards.map(\.title), ["浅色", "跟随系统", "深色"])
        XCTAssertEqual(ui.cards.map(\.chosen), [false, true, false])
        ui.advance(); ui.createCustomPalette()
        model.update { $0.customPalette?.name = "My unchanged name" }
        model.move(to: .language); ui.selectLanguage(.english)
        XCTAssertEqual(model.draft.customPalette?.name, "My unchanged name")
        XCTAssertEqual(L10n.language, launchLanguage)
        XCTAssertNil(state.defaults.object(forKey: AppLanguage.preferenceKey))
        XCTAssertNil(state.defaults.object(forKey: "Docklark.TerminalPaletteID"))
    }
    func testThemePreviewIsImmediateButDoesNotPersistAndTerminalPaletteIsIndependent() throws {
        let (state, _) = try fixture(), oldAppearance = NSApp.appearance
        defer { NSApp.appearance = oldAppearance }
        let appearance = AppearanceSettings(defaults: state.defaults)
        let model = OnboardingCoordinator(draft: OnboardingDraft(), state: state,
            savePalette: { _, _ in true }, applyAppearance: { appearance.apply($0, persist: false) }, enterWorkspace: {})
        for mode in [AppearanceSettings.Mode.light, .dark, .system] {
            model.selectAppearance(mode)
            XCTAssertEqual(appearance.mode, mode)
            if mode == .system { XCTAssertNil(NSApp.appearance) }
            else { XCTAssertEqual(NSApp.appearance?.name, mode == .dark ? .darkAqua : .aqua) }
            XCTAssertNil(state.defaults.object(forKey: "Docklark.Appearance"))
            XCTAssertEqual(model.draft.paletteID, TerminalPalette.darkID)
        }
    }
    func testCustomEditsPreviewAndPersistOnlyTheSelectedScheme() throws {
        let (state, store) = try fixture()
        var saved: [TerminalPalette] = [], entered = 0
        let model = OnboardingCoordinator(draft: OnboardingDraft(), state: state, activeLanguage: .english,
            savePalette: { palette, _ in saved.append(palette); return store.modify { $0.terminalPalettes.append(palette) } },
            applyAppearance: { _ in }, enterWorkspace: { entered += 1 })
        let ui = controller(model); model.move(to: .terminal); ui.createCustomPalette()
        XCTAssertEqual(ui.paletteTable.selectedRow, TerminalPalette.builtIns.count + 1)
        ui.window?.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(ui.paletteTable.selectedRow, TerminalPalette.builtIns.count + 1)
        let editor = try XCTUnwrap(ui.colorEditors.first)
        editor.hex.stringValue = "#123456"; editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: editor.hex))
        XCTAssertEqual(model.draft.customPalette?.foreground, 0x123456)
        XCTAssertEqual(ui.preview.nativeForegroundColor.rgbValue, 0x123456)
        XCTAssertTrue(store.value.terminalPalettes.isEmpty)
        editor.hex.stringValue = "#GGGGGG"; editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: editor.hex))
        XCTAssertFalse(ui.nextButton.isEnabled)
        ui.advance(); XCTAssertEqual(entered, 0)
        editor.hex.stringValue = "#123456"; editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: editor.hex))
        XCTAssertTrue(ui.nextButton.isEnabled)
        let id = model.draft.paletteID
        model.update { $0.paletteID = TerminalPalette.lightID }
        XCTAssertEqual(model.draft.customPalette?.id, id)
        model.finish(); model.finish()
        XCTAssertTrue(saved.isEmpty); XCTAssertEqual(entered, 1)
        XCTAssertEqual(state.defaults.string(forKey: "Docklark.TerminalPaletteID"), TerminalPalette.lightID)
    }
    func testSaveFailurePreservesDraftAndRetrySavesBeforeCompletion() throws {
        let (state, catalog) = try fixture()
        var succeeds = false, entered = 0, writes = 0
        let model = OnboardingCoordinator(draft: OnboardingDraft(), state: state, activeLanguage: .english,
            savePalette: { _, _ in
                writes += 1; XCTAssertEqual(state.defaults.integer(forKey: OnboardingStateStore.completedKey), 0)
                return succeeds
            }, applyAppearance: { _ in }, enterWorkspace: { entered += 1 })
        model.customize(dark: true); model.finish()
        XCTAssertNotNil(model.errorMessage); XCTAssertFalse(model.settingsSaved); XCTAssertEqual(entered, 0)
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .onboarding(model.draft))
        succeeds = true; model.finish(); model.finish()
        XCTAssertEqual(writes, 2); XCTAssertEqual(entered, 1)
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .workspace)
    }
    func testInvalidAdvancedInputSurvivesCollapsingAndLanguageRoundTrip() throws {
        let (state, _) = try fixture(), model = coordinator(state), ui = controller(model)
        model.move(to: .terminal); ui.createCustomPalette(); ui.toggleAdvanced()
        let editor = try XCTUnwrap(ui.colorEditors.last)
        editor.hex.stringValue = "invalid"; editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: editor.hex))
        XCTAssertFalse(ui.nextButton.isEnabled)
        ui.toggleAdvanced(); XCTAssertFalse(ui.nextButton.isEnabled)
        model.move(to: .language); ui.selectLanguage(.simplifiedChinese)
        XCTAssertTrue(ui.nextButton.isEnabled)
        ui.advance(); ui.advance()
        XCTAssertFalse(ui.nextButton.isEnabled)
        ui.toggleAdvanced(); XCTAssertEqual(ui.colorEditors.last?.hex.stringValue, "invalid")
        let restored = try XCTUnwrap(ui.colorEditors.last)
        restored.hex.stringValue = "#123456"; restored.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: restored.hex))
        XCTAssertTrue(ui.nextButton.isEnabled)
        XCTAssertEqual(model.draft.customPalette?.ansi.last, 0x123456)
    }
    func testSelectedCustomPaletteIsSavedAndReloadedUsingExistingCatalogFormat() throws {
        let (state, catalog) = try fixture()
        let model = OnboardingCoordinator(draft: OnboardingDraft(), state: state, activeLanguage: .english,
            savePalette: { palette, _ in catalog.modify { $0.terminalPalettes = [palette] } },
            applyAppearance: { _ in }, enterWorkspace: {})
        model.customize(dark: true)
        model.update { $0.customPalette?.name = "My saved colors"; $0.customPalette?.background = 0x18231F }
        model.finish()
        let restored = try catalog.file.load()
        XCTAssertEqual(restored.terminalPalettes, [try XCTUnwrap(model.draft.customPalette)])
        XCTAssertEqual(state.defaults.string(forKey: "Docklark.TerminalPaletteID"), restored.terminalPalettes.first?.id)
        XCTAssertEqual(restored.schemaVersion, 1)
    }
    func testRestartFailureRetainsSavedSettingsAndRetryDoesNotResaveOrOpenOldLanguageHome() throws {
        let (state, catalog) = try fixture()
        var draft = OnboardingDraft(); draft.language = .simplifiedChinese; draft.step = .terminal
        var restarts = 0, entered = 0
        var failure: ((Error) -> Void)?
        let model = OnboardingCoordinator(draft: draft, state: state, activeLanguage: .english,
            savePalette: { _, _ in XCTFail("Built-in palette must not be saved"); return false }, applyAppearance: { _ in },
            restart: { handler in restarts += 1; failure = handler }, enterWorkspace: { entered += 1 })
        let ui = controller(model)
        XCTAssertEqual(ui.nextButton.title, "完成并重启")
        ui.advance(); ui.advance(); XCTAssertEqual(restarts, 1); XCTAssertEqual(entered, 0)
        failure?(NSError(domain: "test", code: 1))
        XCTAssertTrue(model.restartFailed); XCTAssertEqual(ui.nextButton.title, "重试重启")
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .workspace)
        XCTAssertEqual(state.defaults.string(forKey: AppLanguage.preferenceKey), "zh-Hans")
        ui.advance(); XCTAssertEqual(restarts, 2); XCTAssertEqual(entered, 0)
    }
    func testDelegateReopenAndCloseKeepFreshUserInOneWizard() throws {
        let (state, catalog) = try fixture(), oldMenu = NSApp.mainMenu, oldAppearance = NSApp.appearance
        defer { NSApp.mainMenu = oldMenu; NSApp.appearance = oldAppearance }
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        let delegate = ApplicationDelegate(store: catalog, recents: RecentConnectionsStore(persists: false),
            onboardingState: state, colors: TerminalColorSettings(defaults: state.defaults))
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let ui = try XCTUnwrap(delegate.onboarding), original = try XCTUnwrap(ui.window)
        defer { ui.dismissAfterCompletion() }
        var quits = 0; ui.onQuit = { quits += 1 }
        XCTAssertFalse(ui.windowShouldClose(original)); XCTAssertEqual(quits, 1)
        for _ in 0..<3 { _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false) }
        XCTAssertTrue(delegate.onboarding?.window === original)
        XCTAssertTrue(NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) && $0.delegate is SessionWindowController }.isEmpty)
        XCTAssertNil(state.defaults.object(forKey: "Docklark.Appearance"))
    }
    func testCompletingInActiveLanguageCreatesExactlyOneWorkspaceAndReopenKeepsIt() throws {
        let (state, catalog) = try fixture(), oldMenu = NSApp.mainMenu, oldAppearance = NSApp.appearance
        defer { NSApp.mainMenu = oldMenu; NSApp.appearance = oldAppearance }
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        let delegate = ApplicationDelegate(store: catalog, recents: RecentConnectionsStore(persists: false),
            onboardingState: state, colors: TerminalColorSettings(defaults: state.defaults), allowsConnections: false)
        func workspaces() -> [NSWindow] {
            NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) && $0.delegate is SessionWindowController && $0.isVisible }
        }
        defer { delegate.onboarding?.dismissAfterCompletion(); workspaces().forEach { $0.close() } }
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let ui = try XCTUnwrap(delegate.onboarding)
        ui.selectLanguage(L10n.language); ui.advance(); ui.advance(); ui.advance()
        XCTAssertNil(delegate.onboarding); XCTAssertEqual(workspaces().count, 1)
        let window = try XCTUnwrap(workspaces().first)
        for _ in 0..<3 { _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true) }
        XCTAssertEqual(workspaces().count, 1); XCTAssertTrue(workspaces().first === window)
        XCTAssertEqual(state.route(catalogURL: catalog.file.url), .workspace)
    }
    func testLocalizedLayoutsAndOfflineThumbnailEvidence() async throws {
        let (state, _) = try fixture()
        let model = coordinator(state), ui = controller(model, thumbnails: true)
        for language in AppLanguage.allCases {
            ui.selectLanguage(language)
            for step in OnboardingStep.allCases {
                model.move(to: step)
                for dark in [false, true] {
                    ui.window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    try await Task.sleep(for: .milliseconds(step == .appearance ? 450 : 120))
                    let root = try XCTUnwrap(ui.window?.contentView); root.layoutSubtreeIfNeeded()
                    for control in [ui.heading, ui.subtitle, ui.nextButton!, ui.backButton!] {
                        XCTAssertTrue(root.bounds.contains(control.convert(control.bounds, to: root)))
                        XCTAssertLessThanOrEqual(control.fittingSize.width, control.frame.width + 2, "Clipped: \(control)")
                    }
                    if step == .appearance { XCTAssertTrue(ui.cards.allSatisfy { $0.thumbnail != nil }) }
                    try capture(ui, name: "\(language.rawValue)-\(step)-\(dark ? "dark" : "light")")
                }
            }
            ui.createCustomPalette(); ui.toggleAdvanced()
            XCTAssertEqual(ui.colorEditors.count, 22)
            try await Task.sleep(for: .milliseconds(100))
            try capture(ui, name: "\(language.rawValue)-custom-advanced")
            ui.toggleAdvanced()
        }
    }
    private func capture(_ ui: OnboardingWindowController, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"], let root = ui.window?.contentView else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        ui.preview.frameTick(); root.displayIfNeeded()
        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        if ui.preview.superview != nil, let image = OnboardingThumbnailRenderer.captureTerminal(ui.preview),
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let context = NSGraphicsContext(bitmapImageRep: bitmap) {
            var rect = ui.preview.convert(ui.preview.bounds, to: root)
            rect.origin.y = root.bounds.height - rect.maxY
            let scaleX = CGFloat(bitmap.pixelsWide) / root.bounds.width, scaleY = CGFloat(bitmap.pixelsHigh) / root.bounds.height
            let pixels = CGRect(x: rect.minX * scaleX, y: rect.minY * scaleY, width: rect.width * scaleX, height: rect.height * scaleY)
            let cg = context.cgContext
            cg.saveGState(); cg.concatenate(cg.ctm.inverted())
            cg.setFillColor(ui.preview.nativeBackgroundColor.cgColor); cg.fill(pixels)
            cg.draw(cgImage, in: pixels); cg.restoreGState()
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
}
