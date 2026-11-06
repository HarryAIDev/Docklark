import Foundation

public enum AIAgentMode: String, Codable, CaseIterable, Sendable { case readOnly, suggest }
public enum AIToolPolicy {
    public static let maximumCalls = 8
    public static let maximumDuration: TimeInterval = 120
    public static let definitions: [AIToolDefinition] = [
        .init("get_environment", "Read OS, hostname and login user of the confirmed SSH entry host. Does not establish the foreground terminal cwd."),
        .init("list_directory", "List one directory within the user-confirmed root; path is relative, use . for root.", parameters: ["path": "Relative directory"]),
        .init("read_text", "Read at most 200 lines/32KiB from an ordinary UTF-8 file within the confirmed root. Credentials and symlinks are prohibited.", parameters: ["path": "Relative file"]),
        .init("read_log", "Read the last 200 lines/32KiB from a log within the confirmed root.", parameters: ["path": "Relative log file"]),
        .init("get_disk_usage", "Read filesystem capacity in exact 1024-byte units; do not infer reserved blocks from rounded values."),
        .init("get_resources", "Read CPU, memory, uptime and load from the entry host."),
        .init("get_processes", "Read the top 50 processes, without command arguments that may contain credentials."),
        .init("get_containers", "Read container names, images, IDs and status; do not install Docker."),
        .init("propose_command", "Propose a command for explicit user approval. Never executes without approval; use for all changes or unsupported queries. Afterwards verify with read-only tools.", parameters: ["command": "Exact shell command", "purpose": "Explain expected effects and risks"])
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
        return [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".config", ".netrc", ".npmrc", ".git-credentials", "environ", "mem", "kcore", "credentials", "secrets", "shadow", "gshadow", "passwd", "keychains"].contains(name)
            || name == ".env" || name.hasPrefix(".env.") || name.contains("password") || name.contains("credential")
            || name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519") || [".pem", ".key", ".p12", ".pfx", ".kdbx"].contains(where: name.hasSuffix)
    }
    public static func command(for call: AIToolCall, root: String) throws -> String {
        guard let definition = definitions.first(where: { $0.name == call.name }) else { throw AIError.toolDenied("模型请求了未启用的工具。") }
        let args = try call.parameters()
        guard Set(args.keys) == Set(definition.parameters.keys) else { throw AIError.invalidCommand }
        let prefix = "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin; export PATH; LC_ALL=C; export LC_ALL\n"
        switch call.name {
        case "get_environment": return prefix + "uname -srm; hostname; id -un; printf 'Login directory (not terminal cwd): '; pwd"
        case "get_disk_usage": return prefix + "df -Pk"
        case "get_resources": return RemoteMetricsCommand.script
        case "get_processes": return prefix + "data=$(ps -eo pid=,user=,pcpu=,rss=,comm=) || exit 69; printf '%s\\n' \"$data\" | sort -k3,3nr | head -n 50"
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
            try validateRoot(root)
            let path = args["path"] ?? ""
            guard !path.isEmpty, !path.hasPrefix("/"), path.utf8.count <= 4096,
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !path.split(separator: "/").contains(where: { $0 == ".." || sensitive(String($0)) }) else {
                throw AIError.toolDenied("路径必须在已确认目录内，且不能包含凭据文件或上级目录。")
            }
            // openat + O_NOFOLLOW checks every component, including the root, without TOCTOU symlink escapes.
            return prefix + "command -v python3 >/dev/null 2>&1 || { printf '此文件工具需要远端已有 Python 3；未安装任何组件。\\n'; exit 69; }\npython3 -c " + ShellArgument.quote(fileReader) + " " + [root, path, call.name].map(ShellArgument.quote).joined(separator: " ")
        }
    }
    public static func boundedOutput(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        return AIContextPolicy.redact(AIContextPolicy.bounded(lines.prefix(200).joined(separator: "\n") + (lines.count > 200 ? "\n[超过 200 行，已截断]" : "")))
    }
    private static let fileReader = #"""
import os, sys, stat, json
root, relative, mode = sys.argv[1:]
fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
try:
    parts = [p for p in (root + '/' + relative).split('/') if p and p != '.']
    for index, part in enumerate(parts):
        if part == '..': raise ValueError('Parent traversal denied')
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        if index < len(parts)-1 or mode == 'list_directory': flags |= os.O_DIRECTORY
        nextfd = os.open(part, flags, dir_fd=fd)
        os.close(fd); fd = nextfd
    if mode == 'list_directory':
        names = sorted(os.listdir(fd))
        for name in names[:200]:
            info = os.stat(name, dir_fd=fd, follow_symlinks=False)
            print(json.dumps({'name':name,'bytes':info.st_size,'type':'symlink' if stat.S_ISLNK(info.st_mode) else 'directory' if stat.S_ISDIR(info.st_mode) else 'file'}, ensure_ascii=False))
        if len(names)>200: print('[Directory truncated to 200 entries]')
    else:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode): raise ValueError('Only ordinary files are supported')
        if mode == 'read_log': os.lseek(fd, max(0, info.st_size-32768), os.SEEK_SET)
        data = os.read(fd, 32768)
        if b'\x00' in data: raise ValueError('Binary file refused')
        text = data.decode('utf-8', 'replace').splitlines()
        print('\n'.join(text[-200:] if mode == 'read_log' else text[:200]))
        if info.st_size>len(data) or len(text)>200: print('[File output truncated]')
except Exception as error:
    print('Read refused: ' + type(error).__name__)
    sys.exit(66)
finally:
    os.close(fd)
"""#
}
