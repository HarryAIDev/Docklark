import Foundation

/// Verified through the authenticated sshd process tree or a receipt from the
/// foreground PTY. Never inferred from prompt text or the login directory.
public struct AITerminalContext: Codable, Equatable, Sendable {
    public let directory: String
    public let hostname: String
    public let username: String
    public let process: String
    public let pid: Int
    public let tty: Int
    public let source: String?
    public let terminalDevice: String?
    public var acceptsCommands: Bool?
    public init(directory: String, hostname: String, username: String, process: String, pid: Int, tty: Int, acceptsCommands: Bool = true, source: String? = nil, terminalDevice: String? = nil) {
        self.directory = directory; self.hostname = hostname; self.username = username; self.process = process; self.pid = pid; self.tty = tty
        self.acceptsCommands = acceptsCommands; self.source = source; self.terminalDevice = terminalDevice
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 16384 else { throw AIError.responseTooLarge }
        let value = try JSONDecoder().decode(Self.self, from: data)
        return try validate(value)
    }
    private static func validate(_ value: Self) throws -> Self {
        let validTerminal = value.source == "foreground-terminal"
            ? value.terminalDevice.map { $0.hasPrefix("/dev/") && $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) } == true
            : value.tty > 0
        guard value.pid > 1, validTerminal, value.directory.hasPrefix("/"), value.directory.utf8.count <= 4096,
              !value.directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.hostname.isEmpty, value.hostname.utf8.count <= 256, !value.username.isEmpty, value.username.utf8.count <= 256,
              !value.hostname.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.process.isEmpty, value.process.utf8.count <= 128,
              !["ssh", "docker", "podman", "kubectl", "tmux", "tmux: client", "screen", "mosh-client", "sudo", "su", "nsenter", "lxc-attach"].contains(value.process) else {
            throw AIError.toolDenied("无法确认前台终端的目录。请回到直接连接的 Shell，或固定查询目录。")
        }
        return value
    }
    public func isSameShell(as other: Self) -> Bool {
        let sameTerminal = source == "foreground-terminal" || other.source == "foreground-terminal"
            ? source == other.source && terminalDevice == other.terminalDevice
            : tty == other.tty
        return hostname == other.hostname && username == other.username && pid == other.pid && sameTerminal && process == other.process
    }
    public static func decodeForeground(_ receipt: AITerminalResult) throws -> Self {
        guard receipt.exitCode == 0, !receipt.truncated, receipt.output.utf8.count <= 16384 else { throw AIError.toolDenied("当前终端未能完成目标识别。请确认已进入目标机器的空闲 Shell。") }
        let fields = receipt.output.trimmingCharacters(in: .newlines).components(separatedBy: "\n")
        guard fields.count == 6, let pid = Int(fields[4]) else { throw AIError.toolDenied("当前终端未返回完整的主机和目录信息；未执行后续查询。") }
        let process = String(fields[3].trimmingCharacters(in: .whitespaces).split(separator: "/").last ?? "").drop(while: { $0 == "-" })
        let value = try validate(.init(directory: fields[0], hostname: fields[1], username: fields[2], process: String(process), pid: pid, tty: 0, source: "foreground-terminal", terminalDevice: fields[5]))
        guard ["bash", "zsh", "sh", "dash", "ksh"].contains(value.process) else { throw AIError.toolDenied("当前终端不是兼容的空闲 Shell；未执行后续查询。") }
        return value
    }
    /// A single line preserves the interactive shell's $$ in the capture
    /// subshell. No Python, exec channel or prompt parsing is required.
    public static let foregroundCommand = "printf '%s\\n' \"$(pwd -P)\" \"$(command hostname)\" \"$(command id -un)\" \"$(command ps -p $$ -o comm=)\" \"$$\" \"$(command tty)\""
    public var summary: String {
        "Host: \(hostname)\nUser: \(username)\nTerminal directory: \(directory)\nForeground process: \(process)\nSource: \(source == "foreground-terminal" ? "actual foreground terminal receipt" : "authenticated SSH PTY process"), PID \(pid)"
    }
    public static let command = "exec python3 -c " + ShellArgument.quote(probe)
    static let probe = #"""
import os, sys, json, pwd, socket
records = {}
try:
    for name in os.listdir('/proc'):
        if not name.isdigit(): continue
        try:
            with open('/proc/' + name + '/stat') as f: raw = f.read()
            end = raw.rfind(')'); fields = raw[end + 2:].split()
            records[int(name)] = (int(fields[1]), int(fields[2]), int(fields[4]), int(fields[5]), raw[raw.find('(') + 1:end], fields[19])
        except (OSError, ValueError, IndexError): pass
    pid = os.getpid(); ancestors = set(); anchor = None
    while pid in records and pid not in ancestors:
        ancestors.add(pid)
        if records[pid][4].startswith('sshd'): anchor = pid; break
        pid = records[pid][0]
    if anchor is None: raise ValueError('SSH ancestor unavailable')
    def belongs(pid):
        seen = set()
        while pid in records and pid not in seen:
            if pid == anchor: return True
            seen.add(pid); pid = records[pid][0]
        return False
    candidates = [(pid, row) for pid, row in records.items() if row[2] and pid == row[1] == row[3] and belongs(pid)]
    if len(candidates) != 1: raise ValueError('No unique foreground SSH terminal')
    pid, row = candidates[0]
    if row[4] in ('ssh', 'docker', 'podman', 'kubectl', 'tmux', 'tmux: client', 'screen', 'mosh-client', 'sudo', 'su', 'nsenter', 'lxc-attach'):
        raise ValueError('Nested SSH, a container or a multiplexer needs an explicit target')
    for namespace in ('mnt', 'pid', 'net'):
        if os.stat('/proc/self/ns/' + namespace).st_ino != os.stat('/proc/' + str(pid) + '/ns/' + namespace).st_ino:
            raise ValueError('Foreground terminal is in a different namespace')
    idle = False
    if row[4] in ('bash', 'zsh', 'sh', 'dash', 'fish', 'ksh', 'tcsh', 'csh'):
        with open('/proc/' + str(pid) + '/cmdline', 'rb') as f: arguments = f.read(65536).split(b'\x00')
        arguments = [a for a in arguments if a]
        idle = all(a in (b'-i', b'-l', b'-il', b'-li', b'--login', b'--norc', b'--noprofile', b'-f') for a in arguments[1:])
    cwd_path = ('/proc/' + str(pid) + '/cwd').encode('ascii')
    cwd_bytes = os.readlink(cwd_path)
    directory = cwd_bytes.decode('utf-8')
    with open('/proc/' + str(pid) + '/stat') as f: latest = f.read()
    fields = latest[latest.rfind(')') + 2:].split()
    if fields[19] != row[5] or int(fields[5]) != pid or latest[latest.find('(') + 1:latest.rfind(')')] != row[4] or os.readlink(cwd_path) != cwd_bytes or not os.path.isdir(cwd_bytes):
        raise ValueError('Terminal changed during capture')
    print(json.dumps(dict(directory=directory, hostname=socket.gethostname(), username=pwd.getpwuid(os.stat('/proc/' + str(pid)).st_uid).pw_name, process=row[4], pid=pid, tty=row[2], acceptsCommands=idle)))
except Exception:
    sys.stderr.write('Cannot locate a unique idle Shell on this SSH connection; return to the direct Shell or choose a fixed directory.\n')
    sys.exit(67)
"""#
}
