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
    private var ended = false
    public private(set) var result: AITerminalResult?
    private var truncated = false
    private var begin: Data { Data(("\u{1b}]1337;DocklarkAI=" + nonce + ":BEGIN\u{7}").utf8) }
    private var end: Data { Data(("\u{1b}]1337;DocklarkAI=" + nonce + ":END:").utf8) }
    public init(nonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: ""), maximumBytes: Int = 65536) {
        self.nonce = nonce; self.maximumBytes = max(1, maximumBytes)
    }
    public func commandLine(_ command: String) -> String {
        let safe = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
        let execute = command.contains("\n") ? "/bin/sh -c \"$(printf '%b' " + ShellArgument.quote(safe) + ")\"" : "( " + command + " )"
        return "printf '\\033]1337;DocklarkAI=" + nonce + ":BEGIN\\007'; " + execute + " 2>&1; __dl_ai_result=$?; printf '\\033]1337;DocklarkAI=" + nonce + ":END:%s\\007' \"$__dl_ai_result\"; unset __dl_ai_result"
    }
    private mutating func append(_ bytes: Data) {
        if bytes.count > maximumBytes - output.count { truncated = true }
        output.append(bytes.prefix(max(0, maximumBytes - output.count)))
    }
    public mutating func consume(_ bytes: Data) {
        guard !ended else { return }; pending.append(bytes)
        if !started {
            guard let range = pending.range(of: begin) else {
                if pending.count > begin.count { pending = Data(pending.suffix(begin.count)) }; return
            }
            pending = Data(pending[range.upperBound...]); started = true
        }
        while let marker = pending.range(of: end) {
            let suffix = pending[marker.upperBound...]
            guard let stop = suffix.firstIndex(of: 7) else {
                if suffix.count <= 5 { return }
                append(Data(pending[..<marker.upperBound])); pending = Data(suffix); continue
            }
            let code = String(decoding: pending[marker.upperBound..<stop], as: UTF8.self)
            guard code.utf8.count <= 5, let exit = Int(code), (-255...255).contains(exit) else {
                append(Data(pending[...stop])); pending = Data(pending[pending.index(after: stop)...]); continue
            }
            append(Data(pending[..<marker.lowerBound])); ended = true
            var text = String(decoding: output, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            text = text.replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            if truncated { text += "\n[终端输出较长，AI 采集已截断；完整输出仍在终端中。]" }
            result = .init(output: text, exitCode: exit, truncated: truncated); pending = Data()
            return
        }
        let keep = end.count + 16
        if pending.count > keep {
            let count = pending.count - keep; append(Data(pending.prefix(count))); pending = Data(pending.suffix(keep))
        }
    }
}
