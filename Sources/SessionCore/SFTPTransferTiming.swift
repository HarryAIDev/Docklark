import Foundation

/// All timestamps use the caller's monotonic clock; waiting time is never sampled.
public struct SFTPTransferTiming: Sendable {
    public private(set) var started: TimeInterval?
    public private(set) var ended: TimeInterval?
    public init() {}
    public mutating func start(at now: TimeInterval) {
        guard started == nil, now.isFinite else { return }
        started = now
    }
    public mutating func finish(at now: TimeInterval) {
        guard started != nil, ended == nil, now.isFinite else { return }
        ended = now
    }
    public func bytesPerSecond(bytes: UInt64, at now: TimeInterval) -> UInt64? {
        guard let started else { return nil }
        let elapsed = (ended ?? now) - started
        guard elapsed.isFinite else { return nil }
        let speed = Double(bytes) / max(0.001, elapsed)
        return UInt64(min(speed, Double(Int64.max)))
    }
}
