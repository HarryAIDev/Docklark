import Foundation

public enum AIAgentMode: String, Codable, CaseIterable, Sendable { case confirm, readOnly, trusted, suggest }

/// Keep the approval decision paired with the exact script that passed validation.
public struct AIToolExecution: Sendable {
    public let call: AIToolCall
    public let directory: String
    public let command: String
    public let displayCommand: String
    public let isReadOnly: Bool
    public let mode: AIAgentMode
    public var requiresConfirmation: Bool { mode == .confirm || (mode == .readOnly && !isReadOnly) }

    public init(_ call: AIToolCall, directory: String, mode: AIAgentMode) throws {
        guard mode != .suggest else { throw AIError.toolDenied("仅建议模式不能自动执行命令。") }
        let script = try AIToolPolicy.command(for: call, root: directory)
        self.call = call
        self.directory = directory
        self.mode = mode
        displayCommand = try call.parameters()["command"] ?? script
        if call.name == "propose_command", mode == .readOnly,
           let query = AIToolPolicy.readOnlyQuery(displayCommand, root: directory) {
            command = query
            isReadOnly = true
        } else {
            command = script
            isReadOnly = call.name != "propose_command"
        }
    }
}

public enum AIToolPolicy {
    public static let environmentPrefix = "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin; export PATH; LC_ALL=C; export LC_ALL\n"
    public static let maximumCalls = 20
    public static let maximumDuration: TimeInterval = 300
    public static let definitions: [AIToolDefinition] = [
        .init("get_environment", "Read OS, hostname and user from the actual foreground terminal target."),
        .init("list_directory", "List one directory within the task working directory captured from the terminal (or explicitly fixed by the user). Path is relative; use . for the working directory.", parameters: ["path": "Relative directory"]),
        .init("read_text", "Read at most 200 lines/32KiB from an ordinary UTF-8 file within the confirmed root. Credentials and symlinks are prohibited.", parameters: ["path": "Relative file"]),
        .init("read_log", "Read the last 200 lines/32KiB from a log within the confirmed root.", parameters: ["path": "Relative log file"]),
        .init("get_disk_usage", "Read filesystem capacity in exact 1024-byte units; do not infer reserved blocks from rounded values."),
        .init("get_resources", "Read CPU, memory, uptime and load from the actual foreground terminal target."),
        .init("get_processes", "Read the top 50 processes, without command arguments that may contain credentials."),
        .init("get_services", "List running services using systemd, Upstart or SysV; does not start or stop services."),
        .init("get_listening_ports", "List listening TCP/UDP sockets and visible process names. Missing process names may be a permissions limitation."),
        .init("get_network", "Read network addresses and routes, without changing configuration."),
        .init("run_readonly_command", "Run one validated read-only system query. Supported: pwd, uname, hostname, whoami, id, uptime, df, free, ss, ip, systemctl status/list/is-active/is-enabled, ps -eo pid,user,pcpu,pmem,rss,comm. No pipelines, scripts, redirects or substitutions. Use dedicated tools for files. Other commands require propose_command.", parameters: ["command": "A single read-only query"]),
        .init("get_containers", "Read container names, images, IDs and status; do not install Docker."),
        .init("propose_command", "Run a shell command under the user's current approval mode. Use for changes and queries unsupported by the other tools. Verify changes with read-only tools.", parameters: ["command": "Exact shell command", "purpose": "Explain expected effects and risks"])
    ]
    public static func validateRoot(_ root: String) throws {
        guard root.hasPrefix("/"), root.utf8.count <= 4096,
              !root.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !root.split(separator: "/").contains(where: { $0 == ".." || $0 == "." || sensitive(String($0)) }) else {
            throw AIError.toolDenied("请选择绝对目录；凭据目录不允许自动读取。")
        }
    }
    public static func sensitive(_ component: String) -> Bool {
        let name = component.lowercased()
        return [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".config", ".netrc", ".npmrc", ".git-credentials", ".bash_history", ".zsh_history", ".mysql_history", ".psql_history", ".python_history", "environ", "mem", "kcore", "credentials", "secrets", "shadow", "gshadow", "passwd", "keychains"].contains(name)
            || name == ".env" || name.hasPrefix(".env.") || name.contains("password") || name.contains("credential")
            || name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519") || [".pem", ".key", ".p12", ".pfx", ".kdbx"].contains(where: name.hasSuffix)
    }
    public static func command(for call: AIToolCall, root: String) throws -> String {
        guard let definition = definitions.first(where: { $0.name == call.name }) else { throw AIError.toolDenied("模型请求了未启用的工具。") }
        let args = try call.parameters()
        guard Set(args.keys) == Set(definition.parameters.keys) else { throw AIError.invalidCommand }
        let prefix = environmentPrefix
        switch call.name {
        case "get_environment": return prefix + "uname -srm; hostname; id -un; printf 'Task directory: '; pwd"
        case "get_disk_usage": return prefix + "df -Pk"
        case "get_resources": return RemoteMetricsCommand.script
        case "run_readonly_command": return prefix + (try AIReadOnlyCommand.command(args["command"] ?? "", directory: root))
        case "get_services": return prefix + #"""
            if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
              systemctl list-units --type=service --state=running --no-pager --no-legend --plain
            elif command -v initctl >/dev/null 2>&1; then initctl list
            elif command -v service >/dev/null 2>&1; then service --status-all 2>&1
            elif command -v launchctl >/dev/null 2>&1; then launchctl list
            else printf 'Service listing unavailable\n'; exit 69; fi
            """#
        case "get_listening_ports": return prefix + #"""
            if command -v ss >/dev/null 2>&1; then ss -lntup
            elif command -v netstat >/dev/null 2>&1; then netstat -lntup
            elif command -v lsof >/dev/null 2>&1; then lsof -nP -iTCP -sTCP:LISTEN
            else printf 'Socket listing unavailable\n'; exit 69; fi
            """#
        case "get_network": return prefix + #"""
            if command -v ip >/dev/null 2>&1; then ip -o addr show; ip route show
            elif command -v ifconfig >/dev/null 2>&1; then ifconfig
            else printf 'Network listing unavailable\n'; exit 69; fi
            """#
        case "get_processes": return prefix + "data=$(ps -e -o pid= -o user= -o pcpu= -o rss= -o comm=) || exit 69; printf '%s\\n' \"$data\" | sort -k3,3nr | head -n 50"
        case "get_containers": return prefix + #"""
            command -v docker >/dev/null 2>&1 || { printf 'Docker not installed\n'; exit 69; }
            ids=$(docker ps -aq --no-trunc) || exit 77
            [ -n "$ids" ] || { printf 'No containers\n'; exit 0; }
            count=0
            for id in $ids; do
              case "$id" in *[!0-9a-f]*|'') exit 65;; esac
              count=$((count+1)); [ "$count" -le 100 ] || { printf '[truncated]\n'; break; }
              docker inspect --format '{{.Id}} {{.Name}} {{.Config.Image}} running={{.State.Running}} exit={{.State.ExitCode}}' "$id" || exit 78
            done
            """#
        case "propose_command":
            let command = args["command"] ?? ""; try AICommandPolicy.validate(command)
            try validateRoot(root)
            return "cd " + ShellArgument.quote(root) + " || exit 66\n" + command
        default:
            return try fileCommand(root: root, path: args["path"] ?? "", mode: call.name)
        }
    }
    fileprivate static func readOnlyQuery(_ text: String, root: String) -> String? {
        // Never pass the original shell text to an automatic execution, even
        // when the model labels it read-only or places expansions inside quotes.
        guard !text.contains("$"), !text.contains("`") else { return nil }
        if let query = try? AIReadOnlyCommand.command(text, directory: root) { return environmentPrefix + query }
        guard let filter = AIReadOnlyCommand.logFilter(text),
              let data = try? JSONEncoder().encode(filter.commands) else { return nil }
        return try? fileCommand(root: root, path: filter.path, mode: "filter_log", extra: [String(decoding: data, as: UTF8.self)])
    }
    private static func fileCommand(root: String, path: String, mode: String, extra: [String] = []) throws -> String {
        try validateRoot(root)
        guard !path.isEmpty, !path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !path.split(separator: "/").contains(where: { $0 == ".." || sensitive(String($0)) }) else {
            throw AIError.toolDenied("路径必须在已确认目录内，且不能包含凭据文件或上级目录。")
        }
        // openat + O_NOFOLLOW checks every component, including the root, without TOCTOU symlink escapes.
        let arguments = [root, path, mode] + extra
        let reader = openFile + "\n" + (mode == "filter_log" ? filterLog : readFile) + "\n" + closeFile
        return environmentPrefix + "command -v python3 >/dev/null 2>&1 || { printf '此文件工具需要远端已有 Python 3；未安装任何组件。\\n'; exit 69; }\npython3 -I -c " + ShellArgument.quote(reader) + " " + arguments.map(ShellArgument.quote).joined(separator: " ")
    }
    public static func boundedOutput(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        return AIContextPolicy.redact(AIContextPolicy.bounded(lines.prefix(200).joined(separator: "\n") + (lines.count > 200 ? "\n[超过 200 行，已截断]" : "")))
    }
    private static let openFile = #"""
import os, sys, stat, json, io
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding='utf-8', errors='replace')
root, relative, mode = sys.argv[1:4]
fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
try:
    parts = [p for p in (root + '/' + relative).split('/') if p and p != '.']
    for index, part in enumerate(parts):
        if part == '..': raise ValueError('Parent traversal denied')
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        if index < len(parts)-1 or mode == 'list_directory': flags |= os.O_DIRECTORY
        nextfd = os.open(part, flags, dir_fd=fd)
        os.close(fd); fd = nextfd
    if mode != 'list_directory':
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode): raise ValueError('Only ordinary files are supported')
"""#
    private static let filterLog = #"""
    import subprocess
    commands = json.loads(sys.argv[4])
    source, filters = fd, []
    for command in commands[:-1]:
        child = subprocess.Popen(command, stdin=source, stdout=subprocess.PIPE)
        if filters: source.close()
        filters.append(child)
        source = child.stdout
    status = subprocess.call(commands[-1], stdin=source)
    source.close()
    for child in filters:
        if child.wait() not in (0, 1): status = 2
    sys.exit(status)
"""#
    private static let readFile = #"""
    if mode == 'list_directory':
        names = sorted(os.listdir(fd))
        for name in names[:200]:
            info = os.stat(name, dir_fd=fd, follow_symlinks=False)
            display = os.fsencode(name).decode('utf-8', 'replace')
            print(json.dumps({'name':display,'bytes':info.st_size,'type':'symlink' if stat.S_ISLNK(info.st_mode) else 'directory' if stat.S_ISDIR(info.st_mode) else 'file'}, ensure_ascii=False))
        if len(names)>200: print('[Directory truncated to 200 entries]')
    else:
        if mode == 'read_log': os.lseek(fd, max(0, info.st_size-32768), os.SEEK_SET)
        data = os.read(fd, 32768)
        if b'\x00' in data: raise ValueError('Binary file refused')
        text = data.decode('utf-8', 'replace').splitlines()
        print('\n'.join(text[-200:] if mode == 'read_log' else text[:200]))
        if info.st_size>len(data) or len(text)>200: print('[File output truncated]')
"""#
    private static let closeFile = #"""
except Exception as error:
    print('Read refused: ' + type(error).__name__)
    sys.exit(66)
finally:
    os.close(fd)
"""#
}
