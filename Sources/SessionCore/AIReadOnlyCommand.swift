import Foundation

/// A deliberately small argv grammar. Every argument is re-quoted and no Shell
/// expansion, pipelines, redirects, scripts, pagers, or executable file input is allowed.
public enum AIReadOnlyCommand {
    public static func arguments(_ text: String) throws -> [String] {
        guard !text.isEmpty, text.utf8.count <= 4096 else { throw AIError.invalidCommand }
        var words: [String] = [], word = "", quote: Character?, escaped = false, started = false
        for c in text {
            guard !c.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw AIError.invalidCommand }
            if escaped { word.append(c); escaped = false; started = true; continue }
            if let q = quote {
                if c == q { quote = nil } else if c == "\\" && q == "\"" { escaped = true } else { word.append(c) }
                continue
            }
            if c == "'" || c == "\"" { quote = c; started = true }
            else if c == "\\" { escaped = true; started = true }
            else if c == " " { if started { words.append(word); word = ""; started = false } }
            else {
                guard !";&|<>`$(){}*?[]!#".contains(c) else { throw AIError.invalidCommand }
                word.append(c); started = true
            }
        }
        guard quote == nil, !escaped else { throw AIError.invalidCommand }
        if started { words.append(word) }
        guard !words.isEmpty, words.count <= 32 else { throw AIError.invalidCommand }
        return words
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
        guard valid else { throw AIError.toolDenied("此命令不在自动只读查询范围内。请使用专用文件工具，拆成单条只读命令，或通过 propose_command 请求确认。") }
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
