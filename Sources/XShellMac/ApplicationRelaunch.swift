import AppKit
import SessionCore

/// Relaunch is armed only after the normal quit confirmation succeeds.
@MainActor
final class ApplicationRelaunch {
    static let shared = ApplicationRelaunch()
    private(set) var isRequested = false
    private var cancelHelper: (() -> Void)?
    private let terminate: () -> Void
    private let schedule: () throws -> (() -> Void)
    private let reportError: (Error) -> Void
    private var requestFailure: ((Error) -> Void)?

    init(terminate: @escaping () -> Void = { NSApp.terminate(nil) },
         schedule: @escaping () throws -> (() -> Void) = { try ApplicationRelaunch.scheduleHelper() },
         reportError: @escaping (Error) -> Void = {
             message(L10n.text("language.restart_failed"), L10n.text("language.restart_manually") + "\n" + $0.localizedDescription)
         }) {
        self.terminate = terminate; self.schedule = schedule; self.reportError = reportError
    }

    func request(onFailure: ((Error) -> Void)? = nil) {
        guard !isRequested else { return }
        requestFailure = onFailure; isRequested = true; terminate()
    }

    /// Called by the app delegate after approval, before terminating sessions.
    func prepareForTermination() -> Bool {
        guard isRequested, cancelHelper == nil else { return true }
        do { cancelHelper = try schedule(); return true }
        catch {
            let report = requestFailure ?? reportError
            cancel(); report(error); return false
        }
    }

    func cancel() {
        cancelHelper?(); cancelHelper = nil; isRequested = false; requestFailure = nil
    }

    private static func scheduleHelper() throws -> (() -> Void) {
        let application = Bundle.main.bundleURL
        guard Self.canRelaunch(application), let executable = Bundle.main.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ConfigurationError(L10n.text("language.restart_requires_app"))
        }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        // PID and bundle path are positional arguments, never interpolated into shell code.
        // Waiting for process exit also releases the catalog lock before the new app starts.
        helper.arguments = ["-c", Self.waitAndOpenScript, "Docklark Relaunch",
                            String(ProcessInfo.processInfo.processIdentifier), application.path]
        // In particular, do not inherit the previous UI-language override into the new app.
        helper.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice; helper.standardError = FileHandle.nullDevice
        try helper.run()
        return { if helper.isRunning { helper.terminate() } }
    }

    static func canRelaunch(_ application: URL) -> Bool {
        guard application.isFileURL, application.pathExtension == "app" else { return false }
        let parent = application.deletingLastPathComponent()
        // --run-app deletes its staging bundle as soon as the foreground process exits.
        return !(parent.lastPathComponent.hasPrefix("stage.") && parent.deletingLastPathComponent().lastPathComponent == "packaging.noindex")
    }

    static let waitAndOpenScript = #"""
    while kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done
    exec /usr/bin/open -n -a "$2"
    """#
}
