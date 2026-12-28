import Foundation

/// A deliberately small argv grammar. Single queries are re-quoted. The separate
/// log filter passes validated argument arrays directly to grep and tail.
public enum AIReadOnlyCommand {
    public static func arguments(_ text: String) throws -> [String] {
        let stages = try pipeline(text)
        guard stages.count == 1 else { throw AIError.invalidCommand }
        return stages[0]
    }

    /// Only the log filter accepts more than one stage. A quoted pipe belongs to the pattern.
    private static func pipeline(_ text: String) throws -> [[String]] {
        guard !text.isEmpty, text.utf8.count <= 4096 else { throw AIError.invalidCommand }
        var stages: [[String]] = []
        var words: [String] = [], word = "", quote: Character?, escaped = false, started = false
        for c in text {
            guard !c.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw AIError.invalidCommand }
            if escaped {
                // In double quotes, regex escapes such as "\." keep their backslash.
                if quote == "\"", !["\"", "\\", "$", "`"].contains(c) { word.append("\\") }
                word.append(c); escaped = false; started = true; continue
            }
            if let q = quote {
                if c == q { quote = nil } else if c == "\\" && q == "\"" { escaped = true } else { word.append(c) }
                continue
            }
            if c == "'" || c == "\"" { quote = c; started = true }
            else if c == "\\" { escaped = true; started = true }
            else if c == " " || c == "|" {
                if started { words.append(word); word = ""; started = false }
                if c == "|" {
                    guard !words.isEmpty, words.count <= 32, stages.count < 2 else { throw AIError.invalidCommand }
                    stages.append(words); words = []
                }
            }
            else {
                guard !";&|<>`$(){}*?[]!#".contains(c) else { throw AIError.invalidCommand }
                word.append(c); started = true
            }
        }
        guard quote == nil, !escaped else { throw AIError.invalidCommand }
        if started { words.append(word) }
        guard !words.isEmpty, words.count <= 32 else { throw AIError.invalidCommand }
        return stages + [words]
    }

    /// Rebuild a bounded grep [| grep] | tail pipeline. The file is supplied only
    /// through the verified file descriptor used by the other read-only file tools.
    static func logFilter(_ text: String) -> (path: String, commands: [[String]])? {
        guard var stages = try? pipeline(text), stages.count >= 2, stages[0].count >= 3 else { return nil }
        let tail = stages.removeLast()
        guard tail.first == "tail" else { return nil }
        let count: String
        if tail.count == 2, tail[1].hasPrefix("-") { count = String(tail[1].dropFirst()) }
        else if tail.count == 3, tail[1] == "-n" { count = tail[2] }
        else { return nil }
        guard let lines = Int(count), String(lines) == count, (1...200).contains(lines) else { return nil }
        let path = stages[0].removeLast()
        guard path.hasSuffix(".log"), !path.hasPrefix("-"), !path.hasPrefix("."), !path.contains("/") else { return nil }
        var commands: [[String]] = []
        for stage in stages {
            guard stage.first == "grep", stage.count >= 2, let pattern = stage.last,
                  !pattern.isEmpty, !pattern.hasPrefix("-") else { return nil }
            let flags = stage.dropFirst().dropLast()
            guard flags.allSatisfy({ $0.hasPrefix("-") && $0.count > 1 && $0.dropFirst().allSatisfy("iaEFnvwx".contains) }) else { return nil }
            commands.append(["grep"] + flags + ["--", pattern])
        }
        commands.append(["tail", "-n", count])
        return (path, commands)
    }
    public static func validatedArguments(_ text: String) throws -> [String] {
        let words = try arguments(text), name = words[0], args = Array(words.dropFirst())
        func only(_ allowed: Set<String>) -> Bool { args.allSatisfy(allowed.contains) }
        func flags(_ letters: String) -> Bool { args.allSatisfy { $0.hasPrefix("-") && $0.count > 1 && $0.dropFirst().allSatisfy(letters.contains) } }
        let valid: Bool
        switch name {
        case "pwd": valid = only(["-L", "-P"])
        case "uname": valid = flags("asnrvmpio") || args.isEmpty
        case "hostname", "whoami", "uptime": valid = args.isEmpty
        case "id": valid = only(["-u", "-g", "-un", "-gn", "-G", "-Gn"])
        case "df":
            let paths = args.filter { !$0.hasPrefix("-") }
            valid = paths.count <= 1 && args.allSatisfy { value in
                if value.hasPrefix("-") { return value.count > 1 && value.dropFirst().allSatisfy("hHkPTia".contains) }
                return value == "." || (value.hasPrefix("/") && !value.components(separatedBy: "/").contains(".."))
            }
        case "free": valid = only(["-h", "-m", "-g", "-b", "-k", "-t", "--wide"])
        case "ss": valid = flags("alntup46Hse") || args.isEmpty
        case "ip": valid = [["addr"], ["address"], ["addr", "show"], ["address", "show"], ["-o", "addr"], ["route"], ["route", "show"], ["link", "show"]].contains(args)
        case "ps": valid = args == ["-eo", "pid,user,pcpu,pmem,rss,comm"] || args == ["-eo", "pid,user,pcpu,rss,comm"]
        case "systemctl":
            let actions: Set<String> = ["list-units", "list-unit-files", "list-sockets", "status", "is-active", "is-enabled"]
            let options: Set<String> = ["--user", "--system", "--no-pager", "--plain", "--no-legend", "--all", "--type=service", "--state=running", "--state=failed", "--failed"]
            let positional = args.filter { !$0.hasPrefix("-") }
            valid = positional.first.map(actions.contains) == true && args.allSatisfy { value in
                if value.hasPrefix("-") { return options.contains(value) }
                return value.utf8.count <= 200 && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95, 64].contains($0) }
            }
        default: valid = false
        }
        guard valid else { throw AIError.toolDenied("此命令不在只读查询范围内。请使用专用文件工具，拆成单条只读命令，或通过 propose_command 按当前权限执行。") }
        return words
    }
    public static func command(_ text: String, directory: String) throws -> String {
        let words = try validatedArguments(text)
        if words[0] == "pwd", directory.isEmpty { throw AIError.toolDenied("尚未定位当前终端目录，不能以 SSH 登录目录代替。") }
        if !directory.isEmpty { try AIToolPolicy.validateRoot(directory) }
        var args = Array(words.dropFirst())
        if words[0] == "systemctl", !args.contains("--no-pager") { args.append("--no-pager") }
        return (directory.isEmpty ? "" : "cd " + ShellArgument.quote(directory) + " || exit 66\n") +
            "command " + ([words[0]] + args).map(ShellArgument.quote).joined(separator: " ")
    }
}
