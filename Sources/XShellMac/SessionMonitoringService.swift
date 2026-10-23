import AppKit
import SessionCore

/// One sampler per session generation, shared by panes, inspectors and the overview.
@MainActor
final class SessionMonitoringService {
    static let shared = SessionMonitoringService()
    static let changed = Notification.Name("Docklark.SessionMonitoringChanged")
    @MainActor private final class Entry {
        weak var session: SSHSession?
        let generation: UUID
        let monitor = ResourceMonitor()
        var consumers = Set<UUID>()
        var filesystems: [FilesystemUsage] = []
        var filesystemDate: Date?
        var lastDiskAttempt: Date?
        var filesystemError: String?
        var cancelDisk: (() -> Void)?
        init(_ session: SSHSession) {
            self.session = session
            generation = session.inputGeneration
        }
        isolated deinit {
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
    private init() {
        NotificationCenter.default.addObserver(forName: ResourceMonitorPreferences.changed, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sleeping = true
                self?.refresh()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sleeping = false
                self?.refresh()
            }
        }
    }
    func monitor(for session: SSHSession) -> ResourceMonitor {
        if let entry = entries[session.id], entry.generation == session.inputGeneration || session.state != .connected {
            return entry.monitor
        }
        entries.removeValue(forKey: session.id)
        let entry = Entry(session)
        entries[session.id] = entry
        entry.monitor.canPoll = { [weak self, weak entry] in self?.canPoll(entry) == true }
        entry.monitor.onChange = { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.refreshDisk(entry)
            NotificationCenter.default.post(name: Self.changed, object: self)
        }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        return entry.monitor
    }
    func setDemand(_ consumer: UUID, session: SSHSession?, visible: Bool) {
        for entry in entries.values { entry.consumers.remove(consumer) }
        if visible, let session {
            _ = monitor(for: session)
            entries[session.id]?.consumers.insert(consumer)
        }
        refresh()
    }
    func setOverviewDemand(_ consumer: UUID, sessions: [SSHSession], visible: Bool) {
        for entry in entries.values { entry.consumers.remove(consumer) }
        if visible {
            for session in sessions where session.state == .connected && !session.isAuxiliaryTool {
                _ = monitor(for: session)
                entries[session.id]?.consumers.insert(consumer)
            }
        }
        refresh()
    }
    func release(_ consumer: UUID) { setDemand(consumer, session: nil, visible: false) }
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
        return !entry.consumers.isEmpty && !sleeping && !NSApp.isHidden && session.state == .connected
            && session.inputGeneration == entry.generation && !session.isTransferring && !session.isAuxiliaryTool
    }
    func refresh() {
        for (id, entry) in entries {
            guard let session = entry.session,
                session.inputGeneration == entry.generation || session.state != .connected
            else {
                entries.removeValue(forKey: id)
                continue
            }
            let active = canPoll(entry)
            entry.monitor.configure(
                target: session.resourceMonitorTarget, interval: ResourceMonitorPreferences.shared.interval,
                enabled: ResourceMonitorPreferences.shared.isEnabled && active,
                idleReason: session.auxiliaryUnavailableReason ?? "采集已暂停")
            if !active {
                entry.cancelDisk?()
                entry.cancelDisk = nil
            }
            refreshDisk(entry)
        }
        if entries.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }
    private func refreshDisk(_ entry: Entry) {
        guard canPoll(entry), ResourceMonitorPreferences.shared.isEnabled, entry.cancelDisk == nil,
            entry.lastDiskAttempt.map({ Date().timeIntervalSince($0) >= 30 }) ?? true,
            let target = entry.session?.resourceMonitorTarget
        else { return }
        entry.lastDiskAttempt = Date()
        entry.cancelDisk = RemoteToolExecutor.run(target: target, command: ExtendedMetricsCommand.filesystems) {
            [weak self, weak entry] result in
            guard let self, let entry, entry.session?.inputGeneration == entry.generation else { return }
            entry.cancelDisk = nil
            if case .success(let data) = result, let text = String(data: data, encoding: .utf8),
                var sample = entry.monitor.presentation.sample
            {
                sample.readFilesystemExtension(text)
                entry.filesystems = sample.filesystems
                entry.filesystemDate = Date()
                entry.filesystemError = nil
            }
            if case .failure(let error) = result { entry.filesystemError = error.localizedDescription }
            NotificationCenter.default.post(name: Self.changed, object: self)
        }
    }
}
