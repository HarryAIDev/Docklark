import Foundation

public struct AITerminalResult: Sendable, Equatable {
    public let output: String
    public let exitCode: Int
    public let truncated: Bool
    public init(output: String, exitCode: Int, truncated: Bool) { self.output = output; self.exitCode = exitCode; self.truncated = truncated }
}

/// Receipts are taken from real PTY bytes. Echoed source contains backslash
/// escapes, while only the running command emits the nonce-bearing OSC frames.
public struct AITerminalCapture: Sendable {
    public let nonce: String
    public let maximumBytes: Int
    private var pending = Data()
    private var output = Data()
    private var started = false
    public var hasStarted: Bool { started }
    private var ended = false
    public private(set) var result: AITerminalResult?
    private var truncated = false
    private var begin: Data { Data(("\u{1b}]1337;DocklarkAI=" + nonce + ":BEGIN\u{7}").utf8) }
    private var end: Data { Data(("\u{1b}]1337;DocklarkAI=" + nonce + ":END:").utf8) }
    public init(nonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: ""), maximumBytes: Int = 65536) {
        self.nonce = nonce; self.maximumBytes = max(1, maximumBytes)
    }
    public func commandLine(_ command: String) -> String {
        let execute: String
        if command.contains("\n") || command.utf8.count > 512 {
            // A PTY may still be in canonical mode between commands. A single
            // long encoded line can be truncated before the Shell sees it.
            // Encode each bounded UTF-8 chunk separately; printf concatenates
            // them exactly, including escapes split across chunk boundaries.
            var chunks: [String] = [], chunk = "", bytes = 0
            for scalar in command.unicodeScalars {
                let text = String(scalar), size = text.utf8.count
                if bytes + size > 128 { chunks.append(chunk); chunk = ""; bytes = 0 }
                chunk += text; bytes += size
            }
            if !chunk.isEmpty { chunks.append(chunk) }
            let parts = chunks.map { ShellArgument.quote($0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")) }
            execute = "/bin/sh -c \"$(printf '%b' \\\n" + parts.joined(separator: " \\\n") + ")\""
        } else { execute = "( " + command + " )" }
        return "printf '\\033]1337;DocklarkAI=" + nonce + ":BEGIN\\007'; " + execute + " 2>&1; __dl_ai_result=$?; printf '\\033]1337;DocklarkAI=" + nonce + ":END:%s\\007' \"$__dl_ai_result\"; unset __dl_ai_result"
    }
    private mutating func append(_ bytes: Data) {
        if bytes.count > maximumBytes - output.count { truncated = true }
        output.append(bytes.prefix(max(0, maximumBytes - output.count)))
    }
    public mutating func remainingDisplayOutput() -> Data {
        guard started, !ended else { return Data() }
        var data = pending.range(of: end).map { Data(pending[..<$0.lowerBound]) } ?? pending
        if !data.isEmpty {
            for count in stride(from: min(data.count, end.count), through: 1, by: -1) where data.suffix(count) == end.prefix(count) { data.removeLast(count); break }
        }
        pending = Data(); return data
    }
    /// The terminal receives genuine output, without transport receipts or the
    /// echoed wrapper. The caller presents the exact source command once BEGIN arrives.
    @discardableResult
    public mutating func consume(_ bytes: Data) -> Data {
        guard !ended else { return bytes }; pending.append(bytes)
        var visible = Data()
        if !started {
            guard let range = pending.range(of: begin) else {
                if pending.count > begin.count { pending = Data(pending.suffix(begin.count)) }; return visible
            }
            pending = Data(pending[range.upperBound...]); started = true
        }
        while let marker = pending.range(of: end) {
            let suffix = pending[marker.upperBound...]
            guard let stop = suffix.firstIndex(of: 7) else {
                if suffix.count <= 5 { return visible }
                let part = Data(pending[..<marker.upperBound]); append(part); visible.append(part); pending = Data(suffix); continue
            }
            let code = String(decoding: pending[marker.upperBound..<stop], as: UTF8.self)
            guard code.utf8.count <= 5, let exit = Int(code), (-255...255).contains(exit) else {
                let part = Data(pending[...stop]); append(part); visible.append(part); pending = Data(pending[pending.index(after: stop)...]); continue
            }
            let part = Data(pending[..<marker.lowerBound]); append(part); visible.append(part)
            visible.append(contentsOf: pending[pending.index(after: stop)...]); ended = true
            var text = String(decoding: output, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            text = text.replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            if truncated { text += "\n[终端输出较长，AI 采集已截断；完整输出仍在终端中。]" }
            result = .init(output: text, exitCode: exit, truncated: truncated); pending = Data()
            return visible
        }
        let keep = pending.lastIndex(of: 27).flatMap { start in end.starts(with: pending[start...]) ? pending.distance(from: start, to: pending.endIndex) : nil } ?? 0
        if pending.count > keep {
            let count = pending.count - keep, part = Data(pending.prefix(count)); append(part); visible.append(part); pending = Data(pending.suffix(keep))
        }
        return visible
    }
}
