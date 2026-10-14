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
    public var isStale = false
    public var message = "连接后采集 Linux / macOS 资源"
    public init() {}
}

/// A pane monitors only its currently selected, visible SSH connection. Generation
/// guards reject replies after tab switches, disconnects, reconnects or interval edits.
@MainActor
public final class ResourceMonitor {
    public typealias Completion = (Result<Data, ResourceMonitorError>) -> Void
    public typealias Runner = (RemoteMonitorTarget, @escaping Completion) -> (() -> Void)
    public var onChange: (() -> Void)?
    public var canPoll: () -> Bool = { true }
    public private(set) var presentation = ResourceMonitorPresentation()
    public private(set) var isCollecting = false
    private var target: RemoteMonitorTarget?
    private var interval = ResourceMonitorPreferences.defaultInterval
    private var enabled = true
    private var idleReason = "连接后采集 Linux / macOS 资源"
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
            let job = MonitorProcess(executable: "/usr/bin/ssh", arguments: target.arguments, completion: done)
            return { job.cancel() }
        }
    }
    isolated deinit { timer?.cancel(); cancelRequest?() }

    public func configure(target: RemoteMonitorTarget?, interval: Int, enabled: Bool, idleReason: String) {
        let interval = ResourceMonitorPreferences.intervalRange.contains(interval) ? interval : ResourceMonitorPreferences.defaultInterval
        guard target != self.target || interval != self.interval || enabled != self.enabled || idleReason != self.idleReason else { return }
        invalidate()
        self.target = target; self.interval = interval; self.enabled = enabled; self.idleReason = idleReason
        previous = nil; lastDiagnosticState = nil; presentation = ResourceMonitorPresentation()
        RuntimeLog.shared.record(.info, "monitor", "configured", fields: ["generation": target?.generation.uuidString ?? "none",
            "enabled": String(enabled), "interval": String(interval), "has_target": String(target != nil)])
        presentation.message = !enabled ? "监控已暂停" : (target == nil ? idleReason : "正在采集…")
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
        invalidate(); target = nil; previous = nil; lastDiagnosticState = nil
        presentation = ResourceMonitorPresentation(); onChange?()
    }
    private func invalidate() {
        epoch = UUID(); timer?.cancel(); timer = nil
        let cancel = cancelRequest; cancelRequest = nil; isCollecting = false; cancel?()
    }
    public func refreshNow() {
        guard enabled, let target else { return }
        guard canPoll() else {
            // A hidden/minimised pane retains no apparently-live values. Resume from
            // a fresh baseline when it becomes visible; never stack pending requests.
            if isCollecting {
                epoch = UUID(); let cancel = cancelRequest; cancelRequest = nil; isCollecting = false; cancel?()
            }
            previous = nil; presentation.isStale = presentation.sample != nil
            presentation.message = "窗口不可见 · 暂停采集"; onChange?(); return
        }
        guard !isCollecting else { return }
        if let date = presentation.updatedAt, Date().timeIntervalSince(date) > Double(interval) + 8 {
            presentation.isStale = true; presentation.message = "数据已过期 · 正在重新采集"; onChange?()
        }
        isCollecting = true
        let ticket = epoch
        cancelRequest = runner(target) { [weak self] result in
            guard let self, self.epoch == ticket, self.target == target else { return }
            self.isCollecting = false; self.cancelRequest = nil
            guard self.canPoll() else {
                self.previous = nil; self.presentation.isStale = self.presentation.sample != nil
                self.presentation.message = "窗口不可见 · 暂停采集"; self.onChange?(); return
            }
            do {
                let sample = try RemoteMetricsSample.parse(result.get())
                self.presentation.cpuPercent = sample.cpuPercent(since: self.previous)
                self.previous = sample; self.presentation.sample = sample
                self.presentation.updatedAt = Date(); self.presentation.isStale = false
                self.presentation.message = "采集主机：\(sample.hostname)"
                if self.lastDiagnosticState != "ready" {
                    RuntimeLog.shared.record(.info, "monitor", "sample_ready", fields: ["generation": target.generation.uuidString,
                        "recovered": String(self.lastDiagnosticState != nil), "cpu_baseline_ready": String(self.presentation.cpuPercent != nil)])
                }
                self.lastDiagnosticState = "ready"
            } catch {
                let state = RuntimeLog.errorFields(error).sorted { $0.key < $1.key }.map { $0.value }.joined(separator: ":")
                RuntimeLog.shared.record(.error, "monitor", "sample_failed",
                    fields: RuntimeLog.errorFields(error).merging(["generation": target.generation.uuidString,
                        "stage": { if case .success = result { return "parse" }; return "exec" }()]) { _, new in new },
                    throttleKey: self.lastDiagnosticState == state ? "monitor.sample." + target.generation.uuidString + state : nil)
                self.lastDiagnosticState = state
                self.previous = nil; self.presentation.isStale = self.presentation.sample != nil
                self.presentation.message = error.localizedDescription
            }
            self.onChange?()
        }
    }
}
