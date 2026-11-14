import Foundation

/// A routing hint from KoKo's asset-selection event, never from a shell prompt.
/// The auxiliary channel must independently select and verify this asset before
/// accepting any data or operation. This value contains no authentication data.
public struct SSHAssetEndpoint: Equatable, Sendable {
    public let host: String
    public let username: String
    public var label: String { username + "@" + host }
    public init?(title: String) {
        guard title.hasPrefix("ssh://"), title.utf8.count <= 512,
              let url = URLComponents(string: title), url.scheme == "ssh",
              let host = url.host, let username = url.user, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty, url.port == nil,
              !host.isEmpty, !username.isEmpty,
              host.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,58].contains($0) }),
              username.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0) })
        else { return nil }
        self.host = host; self.username = username
    }
}

/// Incremental, bounded observation of server asset announcements. Ordinary
/// output and credentials are neither retained nor interpreted as identities.
public struct TerminalTargetRoute: Sendable {
    public private(set) var asset: SSHAssetEndpoint?
    public private(set) var isMenu = false
    public private(set) var blocked = false
    public private(set) var revision = 0
    public private(set) var nestedHops: [NestedSSHHop] = []
    private var waitingForShell = false
    private var returning = false
    private var sensitiveInput = false
    private var pending = Data()
    private var tail = ""
    public init() {}
    public mutating func consume(_ bytes: Data) {
        pending.append(bytes)
        while let start = pending.range(of: Data([27,93])) {
            let suffix = pending[start.upperBound...]
            guard let stop = suffix.firstIndex(of: 7) else { pending = Data(pending[start.lowerBound...]); break }
            let payload = String(decoding: pending[start.upperBound..<stop], as: UTF8.self)
            if payload.hasPrefix("2;"), let endpoint = SSHAssetEndpoint(title: String(payload.dropFirst(2))) {
                if endpoint != asset || isMenu || blocked {
                    asset = endpoint; isMenu = false; blocked = false; nestedHops = []; waitingForShell = false; returning = false; revision += 1
                }
            }
            pending = Data(pending[pending.index(after: stop)...])
        }
        if pending.count > 1024 { pending = Data(pending.suffix(1024)) }
        tail = String((tail + String(decoding: bytes, as: UTF8.self)).suffix(1024))
        let plain = tail.replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        let lastLine = plain.components(separatedBy: .newlines).last?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        sensitiveInput = (lastLine.hasSuffix(":") || lastLine.hasSuffix("："))
            && ["password", "passphrase", "verification", "验证码", "密码", "口令"].contains(where: { lastLine.contains($0) })
        if waitingForShell, plain.contains("Permission denied") || plain.contains("Connection refused") || plain.contains("Host key verification failed") || plain.contains("Could not resolve hostname") {
            if !nestedHops.isEmpty { nestedHops.removeLast() }
            waitingForShell = false; blocked = false; revision += 1; tail = ""
        } else if returning, plain.contains("Connection to ") && plain.contains("closed.") {
            if !nestedHops.isEmpty { nestedHops.removeLast() }
            returning = false; blocked = false; revision += 1; tail = ""
        } else if waitingForShell, plain.range(of: "(^|[\\r\\n])[^\\r\\n]{1,180}[#$%] $", options: .regularExpression) != nil {
            // This is only a readiness hint after an explicit SSH command. The
            // route and data are still verified through a separate SSH exchange.
            waitingForShell = false; blocked = false; revision += 1; tail = ""
        }
        // KoKo may return to the search/account view rather than the top-level
        // menu. Both mean that there is no currently selected terminal asset.
        if plain.range(of: "(^|[\\r\\n])(?:Opt|\\[(?:Host|Account|Asset|主机|账号|资产)\\])>[ \\r\\n]*$", options: .regularExpression) != nil {
            if !isMenu || asset != nil || blocked {
                asset = nil; isMenu = true; blocked = false; nestedHops = []; waitingForShell = false; returning = false; revision += 1
            }
            tail = ""
        }
    }
    /// A nested interactive environment cannot safely keep using its parent
    /// channel. Until a new authenticated asset announcement arrives, fail closed.
    public mutating func submitted(_ text: String) {
        guard !isMenu, !blocked, !sensitiveInput, !waitingForShell, !returning else { return }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let first = words.first else { return }
        let executable = first.split(separator: "/").last.map(String.init) ?? ""
        if executable == "ssh", let hop = NestedSSHHop(command: text), nestedHops.count < 8 {
            nestedHops.append(hop); waitingForShell = true; blocked = true; tail = ""; revision += 1; return
        }
        if ["exit", "logout"].contains(executable), !nestedHops.isEmpty {
            returning = true; blocked = true; tail = ""; revision += 1; return
        }
        if ["ssh", "mosh", "telnet", "su", "tmux", "screen", "nsenter"].contains(executable)
            || (executable == "sudo" && words.contains(where: { ["su", "-i", "-s", "ssh"].contains(String($0)) }))
            || (["docker", "podman", "kubectl"].contains(executable) && words.contains("exec")) {
            blocked = true; revision += 1
        }
    }
}

/// Only simple, explicitly submitted interactive SSH invocations are routable.
/// No expansion, command replay, proxy command, host-key bypass or credential is
/// copied. Each auxiliary hop authenticates noninteractively with strict keys.
public struct NestedSSHHop: Equatable, Sendable {
    public let host: String
    public let port: Int
    public let username: String?
    public let identityFile: String?
    public let knownHostsFile: String?
    public var label: String { (username.map { $0 + "@" } ?? "") + host + ":" + String(port) }
    public init?(command: String) {
        guard command.utf8.count < 4096 else { return nil }
        var words: [String] = [], word = "", quote: Character?, escaping = false
        for c in command {
            if escaping { word.append(c); escaping = false; continue }
            if c == "\\", quote != "'" { escaping = true; continue }
            if c == "'" || c == "\"" {
                if quote == c { quote = nil } else if quote == nil { quote = c } else { word.append(c) }
                continue
            }
            if "`$;|&><\n\r".contains(c) { return nil }
            if c.isWhitespace, quote == nil { if !word.isEmpty { words.append(word); word = "" }; continue }
            word.append(c)
        }
        guard quote == nil, !escaping else { return nil }
        if !word.isEmpty { words.append(word) }
        guard words.first?.split(separator: "/").last == "ssh" else { return nil }
        var port = 22, username: String?, identity: String?, knownHosts: String?, destination: String?, i = 1
        while i < words.count {
            let value = words[i]
            if ["-t", "-tt", "-T", "-q", "-v", "-vv", "-vvv", "-4", "-6"].contains(value) { i += 1; continue }
            if value == "--" {
                guard destination == nil, i + 2 == words.count else { return nil }; destination = words[i + 1]; break
            }
            if value.hasPrefix("-p"), value.count > 2 {
                guard let p = Int(value.dropFirst(2)), (1...65535).contains(p) else { return nil }; port = p; i += 1; continue
            }
            if ["-p", "-l", "-i", "-o", "-F"].contains(value) {
                i += 1; guard i < words.count else { return nil }; let option = words[i]
                if value == "-p" { guard let p = Int(option), (1...65535).contains(p) else { return nil }; port = p }
                if value == "-l" { username = option }
                if value == "-i" { guard option.hasPrefix("/") || option.hasPrefix("~/") else { return nil }; identity = option }
                if value == "-F", option != "/dev/null" { return nil }
                if value == "-o" {
                    let parts = option.split(maxSplits: 1, whereSeparator: { $0 == "=" || $0 == " " })
                    guard parts.count == 2 else { return nil }
                    let name = parts[0].lowercased(), setting = String(parts[1])
                    if name == "userknownhostsfile" {
                        guard setting.hasPrefix("/") || setting.hasPrefix("~/") else { return nil }; knownHosts = setting
                    } else { guard ["stricthostkeychecking", "batchmode", "identitiesonly"].contains(name) else { return nil } }
                }
            } else {
                guard !value.hasPrefix("-"), destination == nil else { return nil }; destination = value
            }
            i += 1
        }
        guard let destination else { return nil }
        let endpoint = destination.split(separator: "@", omittingEmptySubsequences: false)
        guard endpoint.count <= 2 else { return nil }
        if endpoint.count == 2 { username = String(endpoint[0]) }
        let host = String(endpoint.last!)
        guard let valid = SSHAssetEndpoint(title: "ssh://" + (username ?? "probe") + "@" + host) else { return nil }
        self.host = valid.host; self.port = port; self.username = username; identityFile = identity; knownHostsFile = knownHosts
    }
    public func wrap(_ command: String, interactive: Bool = false) -> String {
        var args = ["ssh", "-F", "/dev/null", interactive ? "-tt" : "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                    "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
                    "-o", "ClearAllForwardings=yes", "-o", "ConnectTimeout=5", "-p", String(port)]
        if let username { args += ["-l", username] }
        if let identityFile { args += ["-i", identityFile] }
        if let knownHostsFile { args += ["-o", "UserKnownHostsFile=" + knownHostsFile] }
        args += ["--", host, command]
        return args.map(ShellArgument.quote).joined(separator: " ")
    }
}
