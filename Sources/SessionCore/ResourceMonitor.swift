import Foundation

@MainActor
public final class ResourceMonitorPreferences {
    public static let shared = ResourceMonitorPreferences()
    public static let changed = Notification.Name("Docklark.ResourceMonitorPreferencesChanged")
    public static let defaultInterval = 5
    public static let intervalRange = 1...3600
    private let defaults: UserDefaults
    private let intervalKey = "Docklark.ResourceMonitor.IntervalSeconds"
    private let enabledKey = "Docklark.ResourceMonitor.Enabled"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var interval: Int {
        let value = defaults.integer(forKey: intervalKey)
        return Self.intervalRange.contains(value) ? value : Self.defaultInterval
    }
    public var isEnabled: Bool { defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey) }
    @discardableResult
    public func setInterval(_ seconds: Int) -> Bool {
        guard Self.intervalRange.contains(seconds) else { return false }
        defaults.set(seconds, forKey: intervalKey)
        RuntimeLog.shared.record(.info, "monitor", "interval_changed", fields: ["seconds": String(seconds)])
        notify(); return true
    }
    public func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: enabledKey)
        RuntimeLog.shared.record(.info, "monitor", "enabled_changed", fields: ["enabled": String(enabled)])
        notify()
    }
    private func notify() { NotificationCenter.default.post(name: Self.changed, object: self) }
}

public struct ResourceMonitorPresentation: Equatable, Sendable {
    public var sample: RemoteMetricsSample?
    public var cpuPercent: Double?
    public var updatedAt: Date?
    public var networkRates: [String: NetworkRate] = [:]
    public var networkHistory: [String: MetricsHistory] = [:]
    public var filesystemUpdatedAt: Date?
    public var collectionError: String?
    public var filesystemError: String?
    public var cpuBreakdown: [Double]?
    public var detailedCPUBreakdown: [Double]?
    public var perCorePercent: [String: Double] = [:]
    public var diskActivity: [String: DiskActivity] = [:]
    public var blockRates: [String: NetworkRate] = [:]
    public var history = MetricsHistory()
    public var isStale = false
    public var message = L10n.text("common.connect_to_monitor_linux_macos_resources")
    public init() {}
}

/// One connection's sampler, independent of its presentation. Generation guards
/// reject replies after disconnects, reconnects, pauses or interval edits.
@MainActor
public final class ResourceMonitor {
    public typealias Completion = (Result<Data, ResourceMonitorError>) -> Void
    public typealias Runner = (RemoteMonitorTarget, @escaping Completion) -> (() -> Void)
    public var onChange: (() -> Void)?
    public var canPoll: () -> Bool = { true }
    public private(set) var presentation = ResourceMonitorPresentation()
    public private(set) var isCollecting = false
    private var target: RemoteMonitorTarget?
    private var lastTarget: RemoteMonitorTarget?
    private var interval = ResourceMonitorPreferences.defaultInterval
    private var enabled = true
    private var idleReason = L10n.text("common.connect_to_monitor_linux_macos_resources")
    private var epoch = UUID()
    private var previous: RemoteMetricsSample?
    private var lastDiagnosticState: String?
    private var timer: DispatchSourceTimer?
    private var cancelRequest: (() -> Void)?
    private let runner: Runner
    private let schedulesAutomatically: Bool

    public init(schedulesAutomatically: Bool = true, runner: Runner? = nil) {
        self.schedulesAutomatically = schedulesAutomatically
        self.runner = runner ?? { target, done in
            RemoteToolExecutor.run(target: target, command: RemoteMetricsCommand.script,
                                   maximumBytes: RemoteMetricsCommand.maximumBytes, completion: done)
        }
    }
    isolated deinit { timer?.cancel(); cancelRequest?() }

    public func configure(target: RemoteMonitorTarget?, interval: Int, enabled: Bool, idleReason: String) {
        let interval = ResourceMonitorPreferences.intervalRange.contains(interval) ? interval : ResourceMonitorPreferences.defaultInterval
        guard target != self.target || interval != self.interval || enabled != self.enabled || idleReason != self.idleReason else { return }
        let replacingConnection = target != nil && target != lastTarget
        invalidate()
        self.target = target; self.interval = interval; self.enabled = enabled; self.idleReason = idleReason
        if let target { lastTarget = target }
        previous = nil; lastDiagnosticState = nil
        if replacingConnection { presentation = ResourceMonitorPresentation() }
        else {
            presentation.isStale = presentation.sample != nil; presentation.networkRates = [:]
            appendGap(at: Date())
        }
        RuntimeLog.shared.record(.info, "monitor", "configured", fields: ["generation": target?.generation.uuidString ?? "none",
            "enabled": String(enabled), "interval": String(interval), "has_target": String(target != nil)])
        presentation.collectionError = nil
        presentation.message = !enabled ? L10n.text("resource_monitor.monitoring_paused") : (target == nil ? idleReason : L10n.text("resource_monitor.collecting"))
        onChange?()
        guard enabled, target != nil else { return }
        if schedulesAutomatically {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval), leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.refreshNow() } }
            self.timer = timer; timer.resume()
            refreshNow()
        }
    }
    public func stop() {
        invalidate(); target = nil; lastTarget = nil; previous = nil; lastDiagnosticState = nil
        presentation = ResourceMonitorPresentation(); onChange?()
    }
    private func invalidate() {
        RuntimeLog.shared.debug("monitor", "request_invalidated", fields: ["generation": target?.generation.uuidString ?? "none",
            "collecting": String(isCollecting), "epoch": epoch.uuidString])
        epoch = UUID(); timer?.cancel(); timer = nil
        let cancel = cancelRequest; cancelRequest = nil; isCollecting = false; cancel?()
    }
    private func appendGap(at date: Date) {
        let point = MetricsHistoryPoint(date: date, cpu: nil, memory: nil, received: nil, sent: nil)
        presentation.history.append(point)
        for name in presentation.networkHistory.keys { presentation.networkHistory[name]?.append(point) }
    }
    public func refreshNow() {
        RuntimeLog.shared.debug("monitor", "refresh_requested", fields: ["generation": target?.generation.uuidString ?? "none",
            "enabled": String(enabled), "collecting": String(isCollecting)])
        guard enabled, let target else {
            RuntimeLog.shared.debug("monitor", "refresh_skipped", fields: ["reason": enabled ? "no_target" : "disabled"])
            return
        }
        guard canPoll() else {
            RuntimeLog.shared.debug("monitor", "refresh_skipped", fields: ["reason": "unavailable", "generation": target.generation.uuidString])
            if isCollecting {
                epoch = UUID(); let cancel = cancelRequest; cancelRequest = nil; isCollecting = false; cancel?()
            }
            if previous != nil { appendGap(at: Date()) }
            previous = nil; presentation.isStale = presentation.sample != nil; presentation.networkRates = [:]
            presentation.message = L10n.text("resource_monitor.monitoring_paused"); onChange?(); return
        }
        guard !isCollecting else {
            RuntimeLog.shared.debug("monitor", "refresh_skipped", fields: ["reason": "request_in_flight", "generation": target.generation.uuidString])
            return
        }
        if let date = presentation.updatedAt, Date().timeIntervalSince(date) > Double(interval) + 8 {
            presentation.isStale = true; presentation.message = L10n.text("resource_monitor.data_stale_refreshing"); onChange?()
        }
        isCollecting = true
        let ticket = epoch
        let trace = RuntimeTrace("monitor", "sample", fields: ["generation": target.generation.uuidString, "epoch": ticket.uuidString])
        cancelRequest = runner(target) { [weak self] result in
            guard let self, self.epoch == ticket, self.target == target else {
                trace.finish("stale_reply_ignored"); return
            }
            self.isCollecting = false; self.cancelRequest = nil
            guard self.canPoll() else {
                trace.finish("unavailable")
                if self.previous != nil { self.appendGap(at: Date()) }
                self.previous = nil; self.presentation.isStale = self.presentation.sample != nil
                self.presentation.networkRates = [:]
                self.presentation.message = L10n.text("resource_monitor.monitoring_paused"); self.onChange?(); return
            }
            do {
                let bytes = try result.get()
                trace.event("response", fields: ["sample_bytes": String(bytes.count)])
                let sample = try RemoteMetricsSample.parse(bytes)
                let collectedAt = Date()
                if let previous = self.previous, previous.bootTime != sample.bootTime || previous.hostname != sample.hostname {
                    self.presentation.history.reset(); self.presentation.networkHistory = [:]
                }
                self.presentation.cpuPercent = sample.cpuPercent(since: self.previous)
                self.presentation.networkRates = sample.networkRates(since: self.previous)
                self.presentation.cpuBreakdown = sample.cpuBreakdown(since: self.previous)
                self.presentation.detailedCPUBreakdown = sample.detailedCPUBreakdown(since: self.previous)
                self.presentation.perCorePercent = [:]; self.presentation.blockRates = [:]
                self.presentation.diskActivity = sample.diskActivity(since: self.previous)
                if let old = self.previous, old.bootTime == sample.bootTime, old.hostname == sample.hostname, sample.uptime > old.uptime {
                    for (name, ticks) in sample.perCoreTicks {
                        if let before = old.perCoreTicks[name], before.count == ticks.count, ticks.count >= 5,
                           zip(ticks, before).allSatisfy({ $0 >= $1 }) {
                            let delta = zip(ticks, before).map { Double($0 - $1) }, total = delta.reduce(0, +)
                            if total > 0 { self.presentation.perCorePercent[name] = max(0, min(100, 100 * (total - delta[3] - delta[4]) / total)) }
                        }
                    }
                    for block in sample.blockDevices {
                        if let prior = old.blockDevices.first(where: { $0.name == block.name }), block.readBytes >= prior.readBytes, block.writtenBytes >= prior.writtenBytes {
                            self.presentation.blockRates[block.name] = .init(received: Double(block.readBytes - prior.readBytes) / (sample.uptime - old.uptime), sent: Double(block.writtenBytes - prior.writtenBytes) / (sample.uptime - old.uptime))
                        }
                    }
                }
                self.presentation.networkHistory = self.presentation.networkHistory.filter { name, _ in sample.networkInterfaces.contains { $0.name == name } }
                for interface in sample.networkInterfaces {
                    let value = self.presentation.networkRates[interface.name]
                    var history = self.presentation.networkHistory[interface.name] ?? MetricsHistory()
                    history.append(.init(date: collectedAt, cpu: nil, memory: nil, received: value?.received, sent: value?.sent))
                    self.presentation.networkHistory[interface.name] = history
                }
                let rate = sample.defaultInterface.flatMap { self.presentation.networkRates[$0] }
                self.presentation.history.append(.init(date: collectedAt, cpu: self.presentation.cpuPercent, memory: sample.memoryPercent, received: rate?.received, sent: rate?.sent, load: sample.load))
                self.previous = sample; self.presentation.sample = sample
                self.presentation.updatedAt = collectedAt; self.presentation.isStale = false; self.presentation.collectionError = nil
                self.presentation.message = L10n.text("resource_monitor.monitoring_host", "\(sample.hostname)")
                if self.lastDiagnosticState != "ready" {
                    RuntimeLog.shared.record(.info, "monitor", "sample_ready", fields: ["generation": target.generation.uuidString,
                        "recovered": String(self.lastDiagnosticState != nil), "cpu_baseline_ready": String(self.presentation.cpuPercent != nil)])
                }
                trace.finish("parsed", fields: ["platform": sample.platform.rawValue,
                    "cpu_baseline_ready": String(self.presentation.cpuPercent != nil),
                    "cpu_count": String(sample.cpuCount), "memory_estimated": String(sample.memoryIsEstimated)])
                self.lastDiagnosticState = "ready"
            } catch {
                let state = RuntimeLog.errorFields(error).sorted { $0.key < $1.key }.map { $0.value }.joined(separator: ":")
                RuntimeLog.shared.record(.error, "monitor", "sample_failed",
                    fields: RuntimeLog.detailedErrorFields(error).merging(["generation": target.generation.uuidString,
                        "stage": { if case .success = result { return "parse" }; return "exec" }()]) { _, new in new },
                    throttleKey: self.lastDiagnosticState == state ? "monitor.sample." + target.generation.uuidString + state : nil)
                trace.event("failed", fields: RuntimeLog.detailedErrorFields(error))
                self.lastDiagnosticState = state
                self.previous = nil; self.presentation.isStale = self.presentation.sample != nil
                self.presentation.collectionError = error.localizedDescription
                self.presentation.message = error.localizedDescription
                self.presentation.networkRates = [:]
                self.appendGap(at: Date())
            }
            self.onChange?()
        }
    }
}
