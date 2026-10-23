import Foundation

extension SSHPortForward {
    /// The control protocol cancels a forwarding specification, not its saved label or UUID.
    public var runtimeID: String { kind.rawValue + "|" + specification }
    public func updating(kind: Kind, listenPort: Int, destinationHost: String, destinationPort: Int) -> Self {
        var result = self
        result.kind = kind
        result.listenPort = listenPort
        result.destinationHost = destinationHost
        result.destinationPort = destinationPort
        return result
    }
}

/// One authenticated connection generation. Saved edits must not erase a live listener.
public struct SSHForwardRuntimeState: Sendable {
    private var overrides: [String: Bool] = [:]
    private var remembered: [String: SSHPortForward] = [:]
    public init() {}
    public func isRunning(_ rule: SSHPortForward, launched: [SSHPortForward], connected: Bool) -> Bool {
        guard connected else { return false }
        return overrides[rule.runtimeID]
            ?? launched.contains { $0.runtimeID == rule.runtimeID && $0.startsAutomatically }
    }
    public mutating func remember(_ rule: SSHPortForward) { remembered[rule.runtimeID] = rule }
    public mutating func record(_ rule: SSHPortForward, running: Bool) {
        overrides[rule.runtimeID] = running
        if running { remembered[rule.runtimeID] = rule } else { remembered.removeValue(forKey: rule.runtimeID) }
    }
    public func rules(configured: [SSHPortForward], launched: [SSHPortForward], connected: Bool) -> [SSHPortForward] {
        var seen = Set<String>()
        let saved = Set(configured.map(\.runtimeID))
        return (configured + launched + remembered.values.sorted { $0.runtimeID < $1.runtimeID }).filter { rule in
            guard
                saved.contains(rule.runtimeID) || isRunning(rule, launched: launched, connected: connected)
                    || remembered[rule.runtimeID] != nil
            else { return false }
            return seen.insert(rule.runtimeID).inserted
        }
    }
}
