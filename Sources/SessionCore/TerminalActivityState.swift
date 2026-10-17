import Foundation

public struct TerminalTrafficPresentation: Equatable, Sendable {
    public var isSending: Bool
    public var isReceiving: Bool
    public var isActive: Bool { isSending || isReceiving }
    public init(isSending: Bool = false, isReceiving: Bool = false) {
        self.isSending = isSending; self.isReceiving = isReceiving
    }
}

/// Runtime-only state. Transport pulses reset on reconnect; unread output belongs to the tab.
public struct TerminalActivityState: Equatable, Sendable {
    public static let pulseDuration: TimeInterval = 0.25
    public private(set) var hasUnreadOutput = false
    public private(set) var lastSentAt: TimeInterval?
    public private(set) var lastReceivedAt: TimeInterval?
    public init() {}
    @discardableResult
    public mutating func recordOutput(isViewed: Bool) -> Bool {
        let next = !isViewed
        guard next != hasUnreadOutput else { return false }
        hasUnreadOutput = next; return true
    }
    @discardableResult
    public mutating func markRead() -> Bool {
        guard hasUnreadOutput else { return false }
        hasUnreadOutput = false; return true
    }
    public mutating func recordSent(at time: TimeInterval) { lastSentAt = time }
    public mutating func recordReceived(at time: TimeInterval) { lastReceivedAt = time }
    public mutating func resetTraffic() { lastSentAt = nil; lastReceivedAt = nil }
    public func traffic(at time: TimeInterval) -> TerminalTrafficPresentation {
        func active(_ last: TimeInterval?) -> Bool {
            guard let last else { return false }
            return time >= last && time - last < Self.pulseDuration
        }
        return .init(isSending: active(lastSentAt), isReceiving: active(lastReceivedAt))
    }
}

public struct SessionStatusPresentation: Equatable, Sendable {
    public enum Transport: Equatable, Sendable { case ssh2, local }
    public let transport: Transport?
    public let terminalType: String?
    public let columns: Int?
    public let rows: Int?
    public var dimensions: String? {
        guard let columns, let rows else { return nil }
        return "\(columns)×\(rows)"
    }
    public init(state: TerminalSessionState? = nil, terminalType: String = "xterm-256color", columns: Int? = nil, rows: Int? = nil) {
        if state?.isRemote == true { transport = .ssh2 }
        else if state == .local || state == .localFailed { transport = .local }
        else { transport = nil }
        self.terminalType = state == nil ? nil : terminalType
        self.columns = columns.flatMap { $0 > 0 ? $0 : nil }
        self.rows = rows.flatMap { $0 > 0 ? $0 : nil }
    }
}
