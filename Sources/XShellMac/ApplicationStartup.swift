import AppKit
import SessionCore

@MainActor
enum ApplicationStartup {
    // Deliberately preserve the existing identifier: a rename must not create a second app identity.
    static let bundleIdentifier = "dev.harry.xshellmac.prototype"
    private static var processLock: CatalogLock?

    static func isInstallerCopy(_ url: URL, readOnlyVolume: Bool? = nil) -> Bool {
        let path = url.standardizedFileURL.path
        if path.contains("/AppTranslocation/") { return true }
        guard path.hasPrefix("/Volumes/") else { return false }
        return readOnlyVolume ?? ((try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false)
    }
    private static func handleExistingInstance() -> Bool {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first(where: { $0.processIdentifier != ownPID && !$0.isTerminated && $0.activationPolicy == .regular }) else { return false }
        guard let url = existing.bundleURL,
              url.resolvingSymlinksInPath() == Bundle.main.bundleURL.resolvingSymlinksInPath() else {
            NSApp.activate(ignoringOtherApps: true)
            message(L10n.text("application_startup.another_copy_of_docklark_xshellmac_is_running"),
                    L10n.text("application_startup.running_application_n_n_nquit_this_copy_before_opening", "\(existing.bundleURL?.path ?? L10n.text("application_startup.location_unavailable"))"))
            return true
        }
        // Activation alone does not send a reopen event when the last window was closed.
        // Opening the bundle lets the running app restore its workspace without a second catalog.
        if !NSWorkspace.shared.open(url) {
            NSApp.activate(ignoringOtherApps: true)
            message(L10n.text("application_startup.unable_to_restore_docklark_window"), L10n.text("application_startup.quit_the_running_copy_of_docklark_then_reopen_it", "\(url.path)"))
        }
        return true
    }
    static func prepare() -> Bool {
        if handleExistingInstance() { return false }
        if isInstallerCopy(Bundle.main.bundleURL) {
            let candidates = [URL(fileURLWithPath: "/Applications/Docklark.app"),
                              FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Docklark.app")]
            let installed = candidates.first { Bundle(url: $0)?.bundleIdentifier == bundleIdentifier }
            let alert = NSAlert(); alert.messageText = L10n.text("application_startup.install_docklark_in_applications_first")
            alert.informativeText = L10n.text("application_startup.you_opened_a_copy_inside_the_disk_image_drag")
            alert.addButton(withTitle: L10n.text("application_startup.ok"))
            if installed != nil { alert.addButton(withTitle: L10n.text("application_startup.open_installed_version")) }
            if alert.runModal() == .alertSecondButtonReturn, let installed { NSWorkspace.shared.open(installed) }
            return false
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        do {
            processLock = try CatalogLock(url: support.appendingPathComponent("XShellMac/application.lock"))
            return true
        } catch {
            if !handleExistingInstance() {
                NSApp.activate(ignoringOtherApps: true)
                message(L10n.text("application_startup.docklark_is_already_running"), error.localizedDescription)
            }
            return false
        }
    }
}
