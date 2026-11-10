import AppKit
import Darwin
import SessionCore

@main
@MainActor
struct AppMain {
    static func main() {
        if let result = VaultAgentHelper.runIfRequested() { Darwin.exit(result) }
        if let result = SessionBridgeHelper.runIfRequested() { Darwin.exit(result) }
        LanguageSettings.prepareNativeInterface()
        // OpenSSH invokes the same signed executable in accessory mode, before catalog/singleton setup.
        if SSHAskPass.isInvocation { Darwin.exit(SSHAskPass.run()) }
        let application = DocklarkApplication.shared
        application.setActivationPolicy(.regular)
        #if DEBUG
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkLiveValidation") as? Bool == true {
            WorkspacePreview.runLiveValidation(application); return
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkOnboardingPreview") as? Bool == true {
            WorkspacePreview.runOnboarding(application); return
        }
        if Bundle.main.object(forInfoDictionaryKey: "DocklarkOfflinePreview") as? Bool == true {
            WorkspacePreview.run(application); return
        }
        #endif
        RuntimeDiagnostics.shared.start()
        guard ApplicationStartup.prepare() else {
            RuntimeLog.shared.record(.warning, "app", "startup_aborted"); return
        }
        let delegate = ApplicationDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private let appearanceSettings: AppearanceSettings
    private let onboardingState: OnboardingStateStore
    private let colors: TerminalColorSettings
    private let allowsConnections: Bool
    private(set) var onboarding: OnboardingWindowController?
    private var didChooseStartupRoute = false
    private var workspaceReady = false
    private let store: CatalogStore
    private let recents: RecentConnectionsStore
    private var controllers: [SessionWindowController] = []
    private weak var focused: SessionWindowController?
    private var connections: CatalogManagerController?
    private var commands: CatalogManagerController?
    private var quitPending = false
    private var aiFlushPending = false
    private var snapshotTimer: Timer?
    private lazy var snapshots = WorkspaceSnapshotStore.forCatalog(store)
    private lazy var passwordMigration = PasswordMigrationController(store: store)
    private lazy var menuController = WorkspaceMenuController(
        appearance: appearanceSettings, store: store,
        windows: { [weak self] in self?.controllers ?? [] },
        newWindow: { [weak self] in self?.newWindow(nil) },
        manageConnections: { [weak self] in self?.manageConnections(nil) },
        manageCommands: { [weak self] in self?.manageCommands(nil) },
        showHelp: { [weak self] in self?.help(nil) },
        showAbout: { [weak self] in self?.about(nil) },
        isQuitting: { [weak self] in self?.quitPending ?? true },
        showPasswordMigration: { LocalVaultController.shared.showManagement() })
    init(store: CatalogStore = CatalogStore(), recents: RecentConnectionsStore = .shared,
         onboardingState: OnboardingStateStore = OnboardingStateStore(), colors: TerminalColorSettings = .shared,
         allowsConnections: Bool = true) {
        self.store = store; self.recents = recents
        self.onboardingState = onboardingState; self.colors = colors
        self.allowsConnections = allowsConnections
        appearanceSettings = AppearanceSettings(defaults: onboardingState.defaults)
        super.init()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if store.lockedByAnotherInstance {
            RuntimeLog.shared.record(.warning, "app", "catalog_locked")
            message(L10n.text("app_main.another_copy_of_docklark_is_running"), L10n.text("app_main.quit_the_other_copy_then_open_docklark_from_applications"))
            NSApp.terminate(nil); return
        }
        chooseStartupRoute()
    }
    private func chooseStartupRoute() {
        guard !didChooseStartupRoute else { return }
        didChooseStartupRoute = true
        // Decide before apply() or workspace construction can write a default preference.
        switch onboardingState.route(catalogURL: store.file.url) {
        case .workspace: enterWorkspace()
        case .onboarding(let draft):
            appearanceSettings.apply(AppearanceSettings.Mode(rawValue: draft.appearanceMode) ?? .system, persist: false)
            let coordinator = OnboardingCoordinator(draft: draft, state: onboardingState,
                savePalette: { [weak self] palette, _ in
                    guard let self else { return false }
                    let report = self.store.reportError
                    self.store.reportError = { _, _ in } // The wizard presents its own localized error inline.
                    defer { self.store.reportError = report }
                    return self.store.modify { catalog in
                        if let index = catalog.terminalPalettes.firstIndex(where: { $0.id == palette.id }) { catalog.terminalPalettes[index] = palette }
                        else { catalog.terminalPalettes.append(palette) }
                    }
                }, applyAppearance: { [weak self] in self?.appearanceSettings.apply($0, persist: false) },
                enterWorkspace: { [weak self] in self?.enterWorkspace() })
            let controller = OnboardingWindowController(coordinator: coordinator)
            onboarding = controller; controller.present()
        }
    }
    private func enterWorkspace() {
        guard !workspaceReady else { return }
        onboarding?.dismissAfterCompletion(); onboarding = nil; workspaceReady = true
        if allowsConnections, ApplicationStartup.ownsDataDirectory {
            LocalVaultController.shared.configure(store: store)
            store.preparePasswordAccess = { _ in
                do { try await LocalVaultController.shared.ensureUnlocked(); return true }
                catch is CancellationError { return false }
                catch { message(toolText("凭据库未解锁", "Vault is unavailable"), error.localizedDescription); return false }
            }
        }
        let mode = AppearanceSettings.Mode(rawValue: onboardingState.defaults.string(forKey: "Docklark.Appearance") ?? "") ?? .system
        appearanceSettings.apply(mode)
        colors.configure(store: store)
        if let id = onboardingState.defaults.string(forKey: "Docklark.TerminalPaletteID") { colors.apply(id: id) }
        buildMenu()
        if allowsConnections, let last = snapshots.contents.last, !last.windows.isEmpty {
            restoreWorkspace(last)
        } else { newWindow(nil) }
        if allowsConnections {
            snapshotTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.saveWorkspaceState() } }
        }
        NSApp.activate(ignoringOtherApps: true)
        if allowsConnections, ApplicationStartup.ownsDataDirectory {
            Task {
                do { try await LocalVaultController.shared.ensureUnlocked() }
                catch is CancellationError {}
                catch { message(toolText("凭据迁移未完成", "Credential migration incomplete"), error.localizedDescription) }
            }
        }
        if let error = RuntimeDiagnostics.shared.storageError {
            message(L10n.text("app_main.runtime_logging_unavailable"), L10n.text("app_main.nyou_can_continue_using_the_terminal_check_permissions_and", "\(error)", "\(RuntimeDiagnostics.defaultDirectory.path)"))
        }
        if store.loadError != nil { RuntimeLog.shared.record(.error, "app", "catalog_read_only") }
        if let error = store.loadError { message(L10n.text("app_main.original_configuration_preserved"), L10n.text("app_main.nthe_configuration_is_protected_in_read_only_mode_n", "\(error)", "\(store.file.url.path)")) }
    }
    private func workspace() -> SessionWindowController? { focused ?? controllers.first }
    @objc private func newWindow(_ sender: Any?) { _ = makeWindow() }
    private func makeWindow(showsStartPage: Bool = true) -> SessionWindowController? {
        guard !quitPending, workspaceReady else { onboarding?.present(); return nil }
        let controller = SessionWindowController(store: store, allowsConnections: allowsConnections, recents: recents, showsStartPage: showsStartPage, colors: colors)
        controller.onClosed = { [weak self, weak controller] in
            guard let self else { return }
            self.controllers.removeAll { $0 === controller }
            if self.focused === controller { self.focused = self.controllers.last }
        }
        controller.onFocused = { [weak self, weak controller] in self?.focused = controller }
        controller.onSessionChanged = { [weak self] in self?.finishQuitIfReady() }
        controller.onCreateDetachedWindow = { [weak self] in self?.makeWindow(showsStartPage: false) }
        controller.onNewWindow = { [weak self] in self?.newWindow(nil) }
        controller.onManageConnections = { [weak self] in self?.manageConnections(nil) }
        controller.onManageCommands = { [weak self] in self?.manageCommands(nil) }
        controller.restoreNamedWorkspace = { [weak self] in self?.restoreWorkspace($0) }
        controllers.append(controller); focused = controller
        menuController.installMenuRow(in: controller)
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }
    private func restoreWorkspace(_ snapshot: WorkspaceSnapshot) {
        for saved in snapshot.windows {
            guard let window = makeWindow(showsStartPage: false) else { continue }
            do { try window.restore(saved) } catch { window.addHomeTab(); message(toolText("工作区未完整恢复", "Workspace restore incomplete"), error.localizedDescription) }
        }
    }
    private func saveWorkspaceState() {
        guard allowsConnections, !quitPending else { return }
        let windows = controllers.filter(\.acceptsCommandRouting).map { $0.snapshot() }
        guard windows != snapshots.contents.last?.windows else { return }
        _ = snapshots.save(WorkspaceSnapshot(name: "Last workspace", windows: windows), named: false)
    }
    private func openManagedConnection(_ profile: ConnectionProfile) {
        if workspace() == nil { newWindow(nil) }
        workspace()?.open(profile); workspace()?.window?.makeKeyAndOrderFront(nil)
    }
    @objc private func manageConnections(_ sender: Any?) {
        guard workspaceReady else { onboarding?.present(); return }
        ToolCenterCoordinator.shared.show(store: store, page: .connections, workspace: workspace(), onConnect: { [weak self] in self?.openManagedConnection($0) })
    }
    @objc private func manageCommands(_ sender: Any?) {
        guard workspaceReady else { onboarding?.present(); return }
        ToolCenterCoordinator.shared.show(store: store, page: .commands, workspace: workspace(), onConnect: { [weak self] in self?.openManagedConnection($0) })
    }

    @objc private func about(_ sender: Any?) {
        let alert = NSAlert(); alert.messageText = AppIdentity.name
        alert.informativeText = AppIdentity.aboutText
        let site = ActionButton(L10n.text("app_main.visit_docklark_com")) { NSWorkspace.shared.open(AppIdentity.website) }
        site.frame.size = NSSize(width: 210, height: 30); alert.accessoryView = site
        alert.addButton(withTitle: L10n.text("common.close")); alert.runModal()
    }
    @objc private func help(_ sender: Any?) {
        message(L10n.text("app_main.docklark_user_guide", "\(AppIdentity.version)"),
            L10n.text("app_main.the_file_edit_view_tools_tabs_window_and_help", "\(store.file.url.path)"), scrollable: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !quitPending else { return false }
        chooseStartupRoute()
        if let onboarding { onboarding.present(); return false }
        if controllers.isEmpty { newWindow(nil) }
        if let window = workspace()?.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        sender.activate(ignoringOtherApps: true)
        return false // The workspace was restored explicitly; AppKit need not choose another window.
    }
    func applicationWillTerminate(_ notification: Notification) {
        LocalVaultController.shared.shutdown()
        RuntimeLog.shared.record(.info, "app", "terminated")
        RuntimeLog.shared.stop()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        saveWorkspaceState()
        guard !store.isSavingCredentials, !passwordMigration.isRunning, !LocalVaultController.shared.isRunning, !AIStore.isSavingAnyConfiguration else {
            ApplicationRelaunch.shared.cancel()
            message(L10n.text("password_vault.busy"), L10n.text("password_vault.wait_for_save"))
            return .terminateCancel
        }
        RuntimeLog.shared.record(.info, "app", "quit_requested")
        if !quitPending, !SFTPTextEditorController.confirmApplicationTermination() {
            ApplicationRelaunch.shared.cancel(); return .terminateCancel
        }
        if quitPending { return .terminateLater }
        guard controllers.contains(where: { $0.hasRunningSession }) else {
            guard ApplicationRelaunch.shared.prepareForTermination() else { return .terminateCancel }
            if controllers.contains(where: { $0.toolPanels?.assistant != nil }) || AIPersistenceTasks.hasPending {
                quitPending = true; prepareAIShutdown(); controllers.forEach { $0.stopSession() }; return .terminateLater
            }
            controllers.forEach { $0.stopSession() }; return .terminateNow
        }
        guard confirm(L10n.text("app_main.quit_and_disconnect_all_workspaces"), L10n.text("app_main.this_app_s_ssh_sessions_and_file_transfers_will"), accept: L10n.text("app_main.disconnect_quit")) else {
            ApplicationRelaunch.shared.cancel(); return .terminateCancel
        }
        guard ApplicationRelaunch.shared.prepareForTermination() else { return .terminateCancel }
        quitPending = true; prepareAIShutdown(); controllers.forEach { $0.stopSession() }
        return .terminateLater
    }
    private func prepareAIShutdown() {
        aiFlushPending = true
        controllers.forEach { $0.toolPanels?.assistant?.stop() }
        Task { [weak self] in
            await AIPersistenceTasks.flush()
            guard let self else { return }; aiFlushPending = false; finishQuitIfReady()
        }
    }
    private func finishQuitIfReady() {
        if quitPending && !aiFlushPending && !controllers.contains(where: { $0.hasRunningSession }) { NSApp.reply(toApplicationShouldTerminate: true) }
    }
    private func buildMenu() {
        RuntimeDiagnostics.shared.sessions = { [weak self] in self?.controllers.flatMap { $0.sessions } ?? [] }
        RuntimeDiagnostics.shared.observeWorkspaces()
        menuController.installSystemMenu()
    }
}
