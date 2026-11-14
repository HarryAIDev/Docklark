import AppKit
import SessionCore

struct ProcessSnapshot {
    var entries: [RemoteProcessEntry] = []
    var updatedAt: Date?
    var error: String?
    var isLoading = false
    var revision = 0
    var isSynthetic = false
}

/// Visible consumers share one bounded query for each authenticated session generation.
@MainActor
final class ProcessSnapshotService: NSObject {
    static let shared = ProcessSnapshotService()
    static let changed = Notification.Name("Docklark.ProcessSnapshotChanged")
    @MainActor private final class Entry {
        weak var session: SSHSession?
        let generation: UUID
        var snapshot = ProcessSnapshot()
        var lastAttempt = Date.distantPast
        var ticket: UUID?
        var cancel: (() -> Void)?
        init(_ session: SSHSession) { self.session = session; generation = session.monitoringGeneration }
    }
    private var entries: [UUID: Entry] = [:]
    #if DEBUG
    private var offline: [UUID: ProcessSnapshot] = [:]
    func installOffline(_ entries: [RemoteProcessEntry], session: SSHSession) {
        guard Bundle.main.object(forInfoDictionaryKey: "DocklarkOfflinePreview") as? Bool == true, !session.isRunning else { return }
        offline[session.id] = ProcessSnapshot(entries: entries, updatedAt: Date(), revision: 1, isSynthetic: true)
    }
    #endif
    private var consumers: [UUID: UUID] = [:]
    private var timer: Timer?
    private var sleeping = false
    private let runner: ResourceMonitor.Runner
    private let schedulesAutomatically: Bool
    init(schedulesAutomatically: Bool = true, runner: @escaping ResourceMonitor.Runner = { target, done in
        RemoteToolExecutor.run(target: target, command: RemoteToolCommand.processes, completion: done)
    }) {
        self.runner = runner; self.schedulesAutomatically = schedulesAutomatically
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(lifecycleChanged), name: SSHSession.lifecycleChanged, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
    }
    isolated deinit {
        timer?.invalidate()
        for entry in entries.values { entry.cancel?() }
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
    func observe(_ session: SSHSession?, consumer: UUID) {
        if consumers[consumer] != session?.id { release(consumer) }
        guard let session, session.state != .closed else { release(consumer); return }
        if let old = entries[session.id], old.generation != session.monitoringGeneration {
            cancel(old); entries.removeValue(forKey: session.id)
        }
        if entries[session.id] == nil { entries[session.id] = Entry(session) }
        consumers[consumer] = session.id
        if timer == nil, schedulesAutomatically {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common); self.timer = timer
        }
        tick()
    }
    func release(_ consumer: UUID) {
        if let id = consumers.removeValue(forKey: consumer), !consumers.values.contains(id), let entry = entries[id] {
            cancel(entry)
        }
        if consumers.isEmpty { timer?.invalidate(); timer = nil }
    }
    func snapshot(for session: SSHSession) -> ProcessSnapshot {
        #if DEBUG
        if let value = offline[session.id] { return value }
        #endif
        guard let entry = entries[session.id], entry.generation == session.monitoringGeneration else { return ProcessSnapshot() }
        return entry.snapshot
    }
    func refresh(_ session: SSHSession) {
        entries[session.id]?.lastAttempt = .distantPast
        tick()
    }
    @objc private func lifecycleChanged() { tick() }
    @objc private func sleep() { sleeping = true; tick() }
    @objc private func wake() { sleeping = false; tick() }
    private func cancel(_ entry: Entry) {
        guard entry.ticket != nil else { return }
        entry.ticket = nil; entry.snapshot.isLoading = false
        let cancellation = entry.cancel; entry.cancel = nil
        entry.lastAttempt = .distantPast; cancellation?()
    }
    func tick(now: Date = Date()) {
        for (id, entry) in Array(entries) {
            guard let session = entry.session, session.state != .closed, session.monitoringGeneration == entry.generation else {
                cancel(entry); entries.removeValue(forKey: id); continue
            }
            guard consumers.values.contains(id), !sleeping, session.canOpenSFTP, !session.isTransferring,
                  let target = session.resourceMonitorTarget else {
                cancel(entry)
                if !consumers.values.contains(id), now.timeIntervalSince(entry.lastAttempt) > 30 { entries.removeValue(forKey: id) }
                continue
            }
            guard entry.ticket == nil, now.timeIntervalSince(entry.lastAttempt) >= 5 else { continue }
            let ticket = UUID(); entry.ticket = ticket; entry.lastAttempt = now
            entry.snapshot.isLoading = true
            let cancellation = runner(target) { [weak self, weak entry, weak session] result in
                guard let self, let entry, let session, self.entries[id] === entry,
                      entry.ticket == ticket, session.monitoringGeneration == entry.generation, session.canOpenSFTP else { return }
                entry.ticket = nil; entry.cancel = nil; entry.snapshot.isLoading = false
                do {
                    entry.snapshot.entries = try RemoteProcessEntry.parse(result.get())
                    entry.snapshot.updatedAt = Date(); entry.snapshot.error = nil
                } catch { entry.snapshot.error = error.localizedDescription }
                entry.snapshot.revision += 1
                NotificationCenter.default.post(name: Self.changed, object: self, userInfo: ["sessionID": id])
            }
            if entry.ticket == ticket { entry.cancel = cancellation }
        }
    }
}
