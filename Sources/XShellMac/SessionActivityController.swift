import Foundation
import SessionCore

/// Publishes only unread changes and bounded-rate traffic transitions, never terminal contents.
@MainActor
final class SessionActivityController {
    private(set) var state = TerminalActivityState()
    private(set) var traffic = TerminalTrafficPresentation()
    private(set) var generation: UUID
    private(set) var hasBell = false
    var isViewed: () -> Bool = { false }
    var onUnreadChanged: (() -> Void)?
    var onTrafficChanged: (() -> Void)?
    private let clock: () -> TimeInterval
    private let automaticTicks: Bool
    private var timer: Timer?
    private var lastPublishedAt = -TimeInterval.infinity
    init(generation: UUID, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, automaticTicks: Bool = true) {
        self.generation = generation; self.clock = clock; self.automaticTicks = automaticTicks
    }
    isolated deinit { timer?.invalidate() }
    func recordOutput(generation: UUID) {
        guard self.generation == generation else { return }
        if state.recordOutput(isViewed: isViewed()) { onUnreadChanged?() }
    }
    func recordBell(generation: UUID) {
        guard self.generation == generation, !isViewed() else { return }
        hasBell = true; _ = state.recordOutput(isViewed: false); onUnreadChanged?()
    }
    func markRead() {
        let changed = state.markRead() || hasBell
        hasBell = false
        if changed { onUnreadChanged?() }
    }
    func recordReceived(generation: UUID) {
        guard self.generation == generation else { return }
        state.recordReceived(at: clock()); tick(); startTimer()
    }
    func recordSent(generation: UUID) {
        guard self.generation == generation else { return }
        state.recordSent(at: clock()); tick(); startTimer()
    }
    func resetTransport(generation: UUID) {
        self.generation = generation; state.resetTraffic()
        timer?.invalidate(); timer = nil; tick(force: true)
    }
    func tick(force: Bool = false) {
        let now = clock(), next = state.traffic(at: now)
        if next != traffic, force || now - lastPublishedAt >= 0.1 {
            traffic = next; lastPublishedAt = now; onTrafficChanged?()
        }
        if !next.isActive, next == traffic { timer?.invalidate(); timer = nil }
    }
    private func startTimer() {
        guard automaticTicks, timer == nil, state.traffic(at: clock()).isActive else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
}
