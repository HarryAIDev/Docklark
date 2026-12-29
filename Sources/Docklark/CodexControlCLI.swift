import Darwin
import Foundation

enum CodexControlCLI {
    static let usage = """
    docklark-cli tabs
    docklark-cli claim --tab UUID --generation UUID --task NAME [--agent NAME]
    docklark-cli screen|release --lease UUID
    docklark-cli send --lease UUID --request-id N [--enter]  (UTF-8 text on stdin)
    docklark-cli key --lease UUID --request-id N --key KEY
    docklark-cli wait --lease UUID --since REVISION [--timeout-ms 0..60000]

    --agent is a display label (e.g. Codex, Orca, Antigravity), not authentication.
    Keys: Enter, Escape, Tab, Backspace, Delete, Up, Down, Left, Right, Home, End,
          PageUp, PageDown, Ctrl-A through Ctrl-Z. Input IDs increase from 1 per lease.
    """

    static func runIfRequested() -> Int32? {
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--docklark-cli" { arguments.removeFirst() }
        else if URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent != "docklark-cli" { return nil }
        if arguments == ["--help"] || arguments == ["help"] { print(usage); return 0 }
        do {
            var request = try parse(arguments)
            if request.action == .send {
                guard isatty(STDIN_FILENO) == 0 else { throw WireError("pipe_utf8_text_to_stdin") }
                var data = Data()
                while data.count <= 32768, let part = try FileHandle.standardInput.read(upToCount: 32769 - data.count), !part.isEmpty {
                    data.append(part)
                }
                guard data.count <= 32768, let text = String(data: data, encoding: .utf8) else { throw WireError("input_must_be_utf8_and_at_most_32768_bytes") }
                request.text = text
            }
            let reply = try CodexControlWire.exchange(request)
            emit(reply); return reply.ok ? 0 : 1
        } catch { emit(.failure(error.localizedDescription)); return 1 }
    }

    private static func emit(_ reply: CodexControlReply) {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(reply) else { return }
        data.append(10); FileHandle.standardOutput.write(data)
    }

    static func parse(_ args: [String]) throws -> CodexControlRequest {
        guard let verb = args.first, let action = CodexControlRequest.Action(rawValue: verb) else { throw WireError("unknown_command: use --help") }
        let required: Set<String>, optional: Set<String>
        switch action {
        case .tabs: required = []; optional = []
        case .claim: required = ["--tab", "--generation", "--task"]; optional = ["--agent"]
        case .screen, .release: required = ["--lease"]; optional = []
        case .send: required = ["--lease", "--request-id"]; optional = ["--enter"]
        case .key: required = ["--lease", "--request-id", "--key"]; optional = []
        case .wait: required = ["--lease", "--since"]; optional = ["--timeout-ms"]
        }
        var options: [String: String] = [:], index = 1
        while index < args.count {
            let option = args[index]; index += 1
            guard required.contains(option) || optional.contains(option), options[option] == nil else { throw WireError("invalid_or_repeated_option: use --help") }
            if option == "--enter" { options[option] = "true"; continue }
            guard index < args.count else { throw WireError("option_value_required") }
            options[option] = args[index]; index += 1
        }
        guard required.isSubset(of: Set(options.keys)) else { throw WireError("missing_required_option: use --help") }
        func uuid(_ name: String) throws -> UUID? {
            guard let value = options[name] else { return nil }
            guard let id = UUID(uuidString: value) else { throw WireError("invalid_uuid_for_" + name) }; return id
        }
        func number(_ name: String, _ range: ClosedRange<Int>) throws -> Int? {
            guard let value = options[name] else { return nil }
            guard let n = Int(value), range.contains(n) else { throw WireError("invalid_number_for_" + name) }; return n
        }
        return try CodexControlRequest(action: action, tab: uuid("--tab"), generation: uuid("--generation"), task: options["--task"], agent: options["--agent"],
            lease: uuid("--lease"), requestID: number("--request-id", 1...Int.max), enter: options["--enter"] != nil,
            key: options["--key"], since: number("--since", 0...Int.max), timeoutMs: number("--timeout-ms", 0...60000))
    }
}
