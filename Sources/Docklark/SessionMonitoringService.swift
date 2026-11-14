import AppKit
import SessionCore

/// One sampler per session generation, shared by panes, inspectors and the overview.
@MainActor
final class SessionMonitoringService: NSObject {
    static let shared = SessionMonitoringService()
    static let changed = Notification.Name("Docklark.SessionMonitoringChanged")
    @MainActor private final class Entry {
        weak var session: SSHSession?
        let generation: UUID
        let monitor: ResourceMonitor
        var diskTicket: UUID?
        var filesystems: [FilesystemUsage] = []
        var filesystemDate: Date?
        var lastDiskAttempt: Date?
        var filesystemError: String?
        var cancelDisk: (() -> Void)?
        init(_ session: SSHSession, monitor: ResourceMonitor) {
            self.monitor = monitor
            self.session = session
            generation = session.monitoringGeneration
        }
        isolated deinit {
            monitor.onChange = nil
            monitor.stop()
            cancelDisk?()
        }
    }
    private var entries: [UUID: Entry] = [:]
    #if DEBUG
        private var offlinePresentations: [UUID: ResourceMonitorPresentation] = [:]
        func installOfflinePresentation(_ presentation: ResourceMonitorPresentation, session: SSHSession) {
            guard Bundle.main.object(forInfoDictionaryKey: "DocklarkOfflinePreview") as? Bool == true,
                !session.isRunning
            else { return }
            offlinePresentations[session.id] = presentation
        }
    #endif
    private var timer: Timer?
    private var sleeping = false
    private var activity: NSObjectProtocol?
    private let preferences: ResourceMonitorPreferences
    private let schedulesAutomatically: Bool
    private let makeMonitor: () -> ResourceMonitor
    private let diskRunner: ResourceMonitor.Runner
    var hasBackgroundActivity: Bool { activity != nil }
    var isMonitoringEnabled: Bool { preferences.isEnabled && !sleeping }

    init(preferences: ResourceMonitorPreferences = .shared, schedulesAutomatically: Bool = true,
         makeMonitor: @escaping () -> ResourceMonitor = { ResourceMonitor() },
         diskRunner: @escaping ResourceMonitor.Runner = { target, done in
             RemoteToolExecutor.run(target: target, command: ExtendedMetricsCommand.filesystems, completion: done)
         }) {
        self.preferences = preferences
        self.schedulesAutomatically = schedulesAutomatically
        self.makeMonitor = makeMonitor
        self.diskRunner = diskRunner
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(preferencesChanged), name: ResourceMonitorPreferences.changed, object: nil)
        center.addObserver(self, selector: #selector(sessionChanged(_:)), name: SSHSession.lifecycleChanged, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }
    isolated deinit {
        timer?.invalidate()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
    @objc private func preferencesChanged() { refresh() }
    @objc private func sessionChanged(_ note: Notification) {
        guard let session = note.object as? SSHSession, entries[session.id] != nil else { return }
        refresh()
    }
    @objc private func willSleep() { setSleeping(true) }
    @objc private func didWake() { setSleeping(false) }
    func setSleeping(_ value: Bool) { sleeping = value; refresh() }

    /// Registration follows the session, not the lifetime or visibility of a view.
    func register(_ session: SSHSession) {
        guard session.state != .closed else { return }
        _ = monitor(for: session)
        refresh()
    }
    func monitor(for session: SSHSession) -> ResourceMonitor {
        if let entry = entries[session.id], entry.generation == session.monitoringGeneration || session.state != .connected {
            return entry.monitor
        }
        entries.removeValue(forKey: session.id)
        let entry = Entry(session, monitor: makeMonitor())
        entries[session.id] = entry
        entry.monitor.canPoll = { [weak self, weak entry] in self?.canPoll(entry) == true }
        entry.monitor.onChange = { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.refreshDisk(entry)
            self.publish(entry)
        }
        if timer == nil, schedulesAutomatically {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        return entry.monitor
    }
    private func publish(_ entry: Entry) {
        guard let session = entry.session else { return }
        NotificationCenter.default.post(name: Self.changed, object: self, userInfo: ["sessionID": session.id])
    }
    func presentation(for session: SSHSession) -> ResourceMonitorPresentation {
        #if DEBUG
            if Bundle.main.object(forInfoDictionaryKey: "DocklarkOfflinePreview") as? Bool == true,
                let value = offlinePresentations[session.id]
            {
                return value
            }
        #endif
        var value = monitor(for: session).presentation
        if let entry = entries[session.id], value.sample != nil {
            value.sample?.filesystems = entry.filesystems
            value.filesystemUpdatedAt = entry.filesystemDate
            value.filesystemError = entry.filesystemError
        }
        return value
    }
    private func canPoll(_ entry: Entry?) -> Bool {
        guard let entry, let session = entry.session else { return false }
        return preferences.isEnabled && !sleeping && session.canOpenSFTP
            && session.monitoringGeneration == entry.generation
    }
    func refresh() {
        var hasActiveSession = false
        for (id, oldEntry) in Array(entries) {
            guard let session = oldEntry.session, session.state != .closed else {
                entries.removeValue(forKey: id)
                continue
            }
            _ = monitor(for: session)
            guard let entry = entries[id] else { continue }
            let target = session.resourceMonitorTarget
            let active = canPoll(entry) && target != nil
            hasActiveSession = hasActiveSession || active
            if !active { cancelDisk(entry) }
            let reason = sleeping ? L10n.text("session_pane_controller.system_sleeping_monitoring_paused")
                : session.auxiliaryUnavailableReason ?? L10n.text("resource_monitor.monitoring_paused")
            entry.monitor.configure(target: target, interval: preferences.interval,
                                    enabled: preferences.isEnabled && !sleeping, idleReason: reason)
            refreshDisk(entry)
        }
        if hasActiveSession, activity == nil, schedulesAutomatically {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Connected SSH resource monitoring")
        } else if !hasActiveSession, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        if entries.isEmpty { timer?.invalidate(); timer = nil }
    }
    private func cancelDisk(_ entry: Entry) {
        guard entry.diskTicket != nil else { return }
        entry.diskTicket = nil
        let cancel = entry.cancelDisk
        entry.cancelDisk = nil
        entry.lastDiskAttempt = nil
        cancel?()
    }
    private func refreshDisk(_ entry: Entry) {
        guard canPoll(entry), entry.monitor.presentation.sample != nil, entry.diskTicket == nil,
            entry.lastDiskAttempt.map({ Date().timeIntervalSince($0) >= 30 }) ?? true,
            let target = entry.session?.resourceMonitorTarget
        else { return }
        entry.lastDiskAttempt = Date()
        let ticket = UUID()
        entry.diskTicket = ticket
        let cancel = diskRunner(target) { [weak self, weak entry] result in
            guard let self, let entry, entry.diskTicket == ticket, self.canPoll(entry),
                  let session = entry.session, self.entries[session.id] === entry else { return }
            entry.diskTicket = nil
            entry.cancelDisk = nil
            if case .success(let data) = result, let text = String(data: data, encoding: .utf8),
                var sample = entry.monitor.presentation.sample {
                sample.readFilesystemExtension(text)
                entry.filesystems = sample.filesystems
                entry.filesystemDate = Date()
                entry.filesystemError = nil
            }
            if case .failure(let error) = result { entry.filesystemError = error.localizedDescription }
            self.publish(entry)
        }
        if entry.diskTicket == ticket { entry.cancelDisk = cancel }
    }
}
