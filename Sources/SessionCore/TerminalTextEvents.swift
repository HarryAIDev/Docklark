import Foundation

public struct TerminalTextEvent: Equatable, Sendable {
    public let sessionID: UUID
    public let generation: UUID
    public let text: String
    public let completeLine: Bool
    public let date: Date
    public init(sessionID: UUID, generation: UUID, text: String, completeLine: Bool, date: Date = Date()) {
        self.sessionID = sessionID; self.generation = generation; self.text = text; self.completeLine = completeLine; self.date = date
    }
}

/// Incremental UTF-8/ANSI decoder used only after the transfer protocol has been removed.
/// CR replaces a logical line, OSC/DCS strings are never exposed to matching or logs.
public struct TerminalTextDecoder: Sendable {
    private enum Escape: Sendable { case normal, esc, csi, string, stringEsc }
    private var escape = Escape.normal
    private var pending: [UInt8] = []
    private var line = ""
    private var carriageReturn = false
    public init() {}
    public mutating func consume(_ bytes: [UInt8]) -> [(text: String, complete: Bool)] {
        var output: [(String, Bool)] = []
        func flush(_ pending: inout [UInt8], _ line: inout String) {
            if !pending.isEmpty { line += String(decoding: pending, as: UTF8.self); pending.removeAll(keepingCapacity: true) }
        }
        for byte in bytes {
            switch escape {
            case .esc:
                if byte == 91 { escape = .csi }
                else if [93, 80, 94, 95].contains(byte) { escape = .string }
                else { escape = .normal }
                continue
            case .csi:
                if (0x40...0x7E).contains(byte) { escape = .normal }
                continue
            case .string:
                if byte == 7 { escape = .normal } else if byte == 27 { escape = .stringEsc }
                continue
            case .stringEsc: escape = byte == 92 ? .normal : .string; continue
            case .normal: break
            }
            if byte < 0x80 {
                flush(&pending, &line)
                if byte == 27 { escape = .esc; continue }
                if byte == 10 {
                    output.append((line, true)); line = ""; carriageReturn = false; continue
                }
                if byte == 13 { carriageReturn = true; continue }
                if carriageReturn { line = ""; carriageReturn = false }
                if byte == 8 || byte == 127 { if !line.isEmpty { line.removeLast() }; continue }
                if byte == 9 || byte >= 32 { line.append(Character(UnicodeScalar(byte))) }
            } else {
                if carriageReturn { line = ""; carriageReturn = false }
                pending.append(byte)
                let first = pending[0]
                let count = first < 0xC2 ? 1 : first < 0xE0 ? 2 : first < 0xF0 ? 3 : first < 0xF5 ? 4 : 1
                if pending.count >= count { flush(&pending, &line) }
            }
            if line.utf8.count >= 65536 { output.append((line, true)); line = "" }
        }
        if !line.isEmpty { output.append((line, false)) }
        return output
    }
}

public enum BoundedTextMatcher {
    public static func ranges(_ expression: NSRegularExpression, in text: String, limit: Int = 200,
                              budget: TimeInterval = 0.02) -> [NSRange] {
        let value = String(text.prefix(65536))
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        var result: [NSRange] = []
        expression.enumerateMatches(in: value, options: [.reportProgress], range: NSRange(value.startIndex..., in: value)) { match, _, stop in
            if let match, match.range.length > 0 { result.append(match.range) }
            if result.count >= limit || ProcessInfo.processInfo.systemUptime >= deadline { stop.pointee = true }
        }
        return result
    }
}

/// Regex compilation and bounded matching never run on AppKit's input actor.
public actor TerminalOutputMatcher {
    private var cache: [UUID: (TerminalTextRule, NSRegularExpression)] = [:]
    public init() {}
    public func evaluate(_ events: [TerminalTextEvent], rules: [TerminalTextRule], wait: WorkflowStep?) -> (alerts: [UUID], matched: Bool) {
        let text = String(events.map(\.text).joined(separator: "\n").prefix(65536))
        let deadline = ProcessInfo.processInfo.systemUptime + 0.04
        var hits: [UUID] = []
        cache = cache.filter { id, _ in rules.contains { $0.id == id } }
        for rule in rules where rule.enabled {
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            let expression: NSRegularExpression
            if let old = cache[rule.id], old.0 == rule { expression = old.1 }
            else { guard let compiled = try? rule.compiled() else { continue }; expression = compiled; cache[rule.id] = (rule, compiled) }
            if !BoundedTextMatcher.ranges(expression, in: text, limit: 1, budget: 0.005).isEmpty { hits.append(rule.id) }
        }
        let matched: Bool
        if let wait, wait.kind == .waitText { matched = text.contains(wait.text) }
        else if let wait, wait.kind == .waitRegex, let expression = try? NSRegularExpression(pattern: wait.text) {
            matched = !BoundedTextMatcher.ranges(expression, in: text, limit: 1, budget: 0.01).isEmpty
        } else { matched = false }
        return (hits, matched)
    }
}

public struct WorkflowExecution: Sendable {
    public enum State: Equatable, Sendable { case ready, running, waiting, paused, completed, stopped(String) }
    public private(set) var state = State.ready
    public private(set) var index = 0
    public let workflow: TerminalWorkflow
    public let generation: UUID
    public private(set) var startedAt: TimeInterval = 0
    public init(workflow: TerminalWorkflow, generation: UUID) { self.workflow = workflow; self.generation = generation }
    public var step: WorkflowStep? { workflow.steps.indices.contains(index) ? workflow.steps[index] : nil }
    public mutating func begin(at now: TimeInterval) { state = .running; startedAt = now }
    public mutating func wait() { state = .waiting }
    public mutating func pause() { state = .paused }
    public mutating func stop(_ reason: String) { state = .stopped(reason) }
    public mutating func advance(at now: TimeInterval) {
        index += 1; startedAt = now; state = index == workflow.steps.count ? .completed : .running
    }
    public mutating func consume(_ event: TerminalTextEvent, at now: TimeInterval) {
        guard event.generation == generation, state == .waiting, let step,
              step.kind == .waitText || step.kind == .waitRegex else { return }
        let matched: Bool
        if step.kind == .waitText { matched = event.text.contains(step.text) }
        else { matched = (try? NSRegularExpression(pattern: step.text)).map { !BoundedTextMatcher.ranges($0, in: event.text, limit: 1).isEmpty } ?? false }
        if matched { advance(at: now) }
    }
    public mutating func tick(at now: TimeInterval, generation current: UUID, available: Bool) {
        guard state == .running || state == .waiting || state == .paused else { return }
        if current != generation || !available { stop("会话已变化、断开或正在传输 / Session changed, disconnected or transferring") }
        else if state == .waiting, let step, now - startedAt >= step.timeout { stop("等待超时 / Wait timed out") }
    }
}
