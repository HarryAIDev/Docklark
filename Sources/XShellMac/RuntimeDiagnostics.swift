import AppKit
import SessionCore
import UniformTypeIdentifiers

/// AppKit integration stays on MainActor; exports run on a worker and never read terminal buffers.
@MainActor
final class RuntimeDiagnostics: NSObject {
    static let shared = RuntimeDiagnostics()
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Docklark", isDirectory: true)
    }
    var sessions: () -> [SSHSession] = { [] }
    private var states: [UUID: String] = [:]
    private var selections: [UUID: String] = [:]
    private var transferStates: [UUID: ZTransferDiagnostic] = [:]
    private var observing = false
    private var exporting = false
    private var startupError: String?
    var storageError: String? { RuntimeLog.shared.lastError ?? startupError }
    private var metadata: [String: String] {
        var values = ["version": AppIdentity.version, "build": AppIdentity.build,
                      "os": ProcessInfo.processInfo.operatingSystemVersionString,
                      "diagnostics_revision": "20261014-runtime-v2",
                      "log_level": RuntimeLog.shared.verbosity.rawValue.uppercased(),
                      "source_commit": Bundle.main.object(forInfoDictionaryKey: "DocklarkCommit") as? String ?? "unpackaged",
                      "path_validator": SSHControlPath.validatorRevision,
                      "ssh_executable_available": String(FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh"))]
        #if arch(arm64)
        values["architecture"] = "arm64"
        #else
        values["architecture"] = "x86_64"
        #endif
        values["app_location"] = Bundle.main.bundleURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "<HOME>")
        return values
    }
    func start() {
        RuntimeLogPreferences.shared.apply()
        do {
            try RuntimeLog.shared.start(directory: Self.defaultDirectory)
            startupError = nil
            RuntimeLog.shared.record(.info, "app", "started", fields: metadata)
            recordPathSelfCheck()
        } catch {
            let error = error as NSError
            startupError = "\(error.domain)：\(error.code)"
        }
    }
    func setVerbosity(_ value: RuntimeLog.Verbosity) {
        RuntimeLogPreferences.shared.setVerbosity(value)
        if value == .debug {
            RuntimeLog.shared.record(.info, "diagnostics", "debug_enabled", fields: metadata)
            recordPathSelfCheck()
            captureSessions(force: true)
        }
    }
    private func recordPathSelfCheck() {
        let path = SSHControlPath.sessionDirectoryPath() + "/m"
        let validation = SSHControlPath.validation(path)
        RuntimeLog.shared.record(validation.isValid && validation.aliasFits ? .info : .error,
                                 "diagnostics", "control_path_self_check", fields: validation.fields)
    }
    func observeWorkspaces() {
        guard !observing else { return }; observing = true
        // refreshStatus posts this on MainActor for both state changes and transfer updates.
        NotificationCenter.default.addObserver(self, selector: #selector(workspaceChanged(_:)),
            name: WorkspaceCommandController.recipientsChanged, object: nil)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: nil)
        }
    }
    @objc private func workspaceChanged(_ notification: Notification) {
        if let workspace = notification.object as? SessionWindowController {
            let tab = workspace.selectedTabID?.uuidString ?? "none", pane = workspace.layout.activePane.uuidString
            let signature = tab + ":" + pane
            if selections[workspace.workspaceID] != signature {
                if selections.count >= 128 { selections.removeAll() }
                selections[workspace.workspaceID] = signature
                RuntimeLog.shared.debug("ui", "workspace_selection_changed", fields: ["workspace": workspace.workspaceID.uuidString,
                    "tab": tab, "pane": pane, "session_count": String(workspace.sessions.count)])
            }
        }
        captureSessions()
    }
    @objc private func windowChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        RuntimeLog.shared.debug("ui", "window_event", fields: ["notification": notification.name.rawValue,
            "window_number": String(window.windowNumber), "key": String(window.isKeyWindow)])
    }
    private func captureSessions(force: Bool = false) {
        let sessions = self.sessions(), ids = Set(sessions.map(\.id))
        for id in Array(states.keys) where !ids.contains(id) {
            RuntimeLog.shared.record(.info, "ssh", "tab_removed", fields: ["tab": id.uuidString])
            states.removeValue(forKey: id); transferStates.removeValue(forKey: id)
        }
        for session in sessions {
            if let diagnostic = session.transferDiagnostics.last,
               force || transferStates[session.id] != diagnostic {
                transferStates[session.id] = diagnostic
                // ZTransferDiagnostic is a bounded metadata DTO; never inspect file contents or PTY bytes.
                RuntimeLog.shared.record(diagnostic.retry > 0 ? .warning : .info, "zmodem", "protocol_state",
                    fields: ["tab": session.id.uuidString, "generation": session.inputGeneration.uuidString,
                        "code": diagnostic.code, "phase": diagnostic.phase, "offset": String(diagnostic.offset),
                        "buffered_bytes": String(diagnostic.bufferedBytes), "retry": String(diagnostic.retry)],
                    throttleKey: diagnostic.retry > 0 || force ? nil : "zmodem." + session.id.uuidString + diagnostic.code + diagnostic.phase)
            }
            let state = String(describing: session.state)
            let signature = "\(state):\(session.inputGeneration):\(session.isTransferring)"
            guard force || states[session.id] != signature else { continue }
            states[session.id] = signature
            var fields = ["tab": session.id.uuidString, "generation": session.inputGeneration.uuidString,
                          "state": state, "transferring": String(session.isTransferring)]
            if session.state == .connected {
                // Inspect only. Do not create channels, run commands or change monitor preferences.
                let path = session.connectionChannel?.target.socketPath ??
                    SSHControlPath.sessionDirectoryPath(id: session.inputGeneration) + "/m"
                fields.merge(SSHControlSocket.inspect(path).fields) { _, new in new }
            }
            RuntimeLog.shared.record(session.state == .localFailed ? .error : .info, "ssh",
                                     force ? "session_snapshot" : "state_changed", fields: fields)
        }
    }
    func openDirectory() {
        RuntimeLog.shared.record(.info, "diagnostics", "open_directory")
        guard let directory = RuntimeLog.shared.directoryURL,
              NSWorkspace.shared.open(directory) else {
            message(L10n.text("runtime_diagnostics.unable_to_open_logs_folder"), L10n.text("runtime_diagnostics.folder_n", "\(Self.defaultDirectory.path)", "\(storageError ?? L10n.text("runtime_diagnostics.the_folder_does_not_exist_or_finder_could_not"))"))
            return
        }
    }
    func exportLogs() {
        let trace = RuntimeTrace("diagnostics", "export_dialog")
        guard !exporting else { trace.finish("already_exporting"); return }
        guard RuntimeLog.shared.directoryURL != nil else {
            trace.finish("storage_unavailable")
            message(L10n.text("runtime_diagnostics.runtime_logging_unavailable"), L10n.text("runtime_diagnostics.ncheck_permissions_and_available_disk_space_for", "\(storageError ?? L10n.text("runtime_diagnostics.logging_has_not_been_initialized"))", "\(Self.defaultDirectory.path)"))
            return
        }
        let panel = NSSavePanel()
        panel.title = L10n.text("runtime_diagnostics.export_docklark_diagnostic_logs")
        panel.message = L10n.text("runtime_diagnostics.exports_runtime_diagnostics_only_terminal_contents_typed_commands_passwords")
        panel.allowedContentTypes = [UTType(filenameExtension: "log") ?? .plainText]
        let formatter = DateFormatter(); formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "Docklark-diagnostics-\(formatter.string(from: Date())).log"
        guard panel.runModal() == .OK, let destination = panel.url else { trace.finish("cancelled"); return }
        trace.event("destination_chosen")
        captureSessions(force: true)
        RuntimeLog.shared.record(.info, "diagnostics", "export_requested", fields: metadata)
        exporting = true
        Task { @MainActor in
            let result = await Task.detached(priority: .utility) {
                Result { try RuntimeLog.shared.export(to: destination) }
            }.value
            exporting = false
            switch result {
            case .success:
                RuntimeLog.shared.record(.info, "diagnostics", "export_completed")
                trace.finish()
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            case .failure(let error):
                RuntimeLog.shared.record(.error, "diagnostics", "export_failed", fields: RuntimeLog.detailedErrorFields(error))
                trace.fail(error)
                message(L10n.text("runtime_diagnostics.unable_to_export_diagnostic_logs"), L10n.text("runtime_diagnostics.nchoose_a_location_outside_the_logs_folder_and_check", "\(error.localizedDescription)"))
            }
        }
    }
}
