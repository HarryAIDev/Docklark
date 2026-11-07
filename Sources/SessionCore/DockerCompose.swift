import Foundation

public enum ComposeCLI: String, Codable, Sendable {
    case plugin, standalone, missing, dockerMissing = "docker_missing"
    public var command: String { self == .plugin ? "docker compose" : "docker-compose" }
}

public struct ComposeProject: Codable, Equatable, Sendable {
    public var name: String
    public var directory: String
    public var files: [String]
    public init(name: String, directory: String, files: [String]) {
        self.name = name
        self.directory = directory
        self.files = files
    }
    public static func validName(_ value: String) -> Bool {
        guard let first = value.utf8.first, (97...122).contains(first) || (48...57).contains(first), value.utf8.count <= 256 else { return false }
        return value.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
    public static func validPath(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 4096 && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    public func validate() throws {
        guard Self.validName(name), Self.validPath(directory), (1...16).contains(files.count), files.allSatisfy(Self.validPath) else {
            throw ConfigurationError("请填写有效项目名、绝对工作目录及配置文件路径。项目名使用小写字母、数字、下划线或连字符。 / Check the project name and absolute paths.")
        }
    }
}

public struct ComposeService: Equatable, Sendable {
    public let id: String
    public let container: String
    public let image: String
    public let project: String
    public let name: String
    public let directory: String
    public let configFiles: String
    public let state: String
    public let exitCode: Int
}

public struct ComposeInventory: Equatable, Sendable {
    public let cli: ComposeCLI
    public let daemonAvailable: Bool
    public let services: [ComposeService]
    public let cliVersion: String
    public var usesLegacyProjectNames: Bool {
        guard cli == .standalone else { return false }
        let numbers = cliVersion.split(separator: ".").prefix(2).compactMap { Int($0) }
        return numbers.count == 2 && numbers[0] == 1 && numbers[1] < 21
    }
    public func actualProjectName(_ name: String) -> String {
        guard usesLegacyProjectNames else { return name }
        return String(decoding: name.utf8.filter { (97...122).contains($0) || (48...57).contains($0) }, as: UTF8.self)
    }
    public var names: [String] { Array(Set(services.map(\.project))).sorted() }
    public func discoveredProject(_ name: String) -> ComposeProject? {
        let records = services.filter { $0.project == name }
        guard let first = records.first, !first.configFiles.contains(","), !first.configFiles.isEmpty,
              records.allSatisfy({ $0.directory == first.directory && $0.configFiles == first.configFiles }) else { return nil }
        let project = ComposeProject(name: name, directory: first.directory, files: [first.configFiles])
        return (try? project.validate()) == nil ? nil : project
    }
    public static func parse(_ data: Data) throws -> Self {
        guard data.count <= 1024 * 1024, let text = String(data: data, encoding: .utf8) else { throw ResourceMonitorError.outputLimit }
        let lines = text.components(separatedBy: .newlines)
        guard let header = lines.first(where: { $0.hasPrefix("DOCKLARK_COMPOSE\t") }),
              let cli = ComposeCLI(rawValue: String(header.dropFirst("DOCKLARK_COMPOSE\t".count))) else { throw ResourceMonitorError.invalidSample }
        var services: [ComposeService] = []
        for line in lines where line.hasPrefix("service\t") {
            let fields = line.components(separatedBy: "\t")
            guard fields.count == 10 else { throw ResourceMonitorError.invalidSample }
            let strings = try fields[1...7].map(GoQuotedString.decode)
            guard RemoteContainer.validID(strings[0]), ComposeProject.validName(strings[3]),
                  ["running", "paused", "exited"].contains(fields[8]), let exit = Int(fields[9]) else { throw ResourceMonitorError.invalidSample }
            services.append(ComposeService(id: strings[0], container: String(strings[1].drop(while: { $0 == "/" })), image: strings[2],
                                           project: strings[3], name: strings[4], directory: strings[5], configFiles: strings[6], state: fields[8], exitCode: exit))
        }
        let version = lines.first(where: { $0.hasPrefix("DOCKLARK_COMPOSE_VERSION\t") }).map { String($0.dropFirst("DOCKLARK_COMPOSE_VERSION\t".count)) } ?? ""
        return Self(cli: cli, daemonAvailable: lines.contains("daemon\tready"), services: services, cliVersion: version)
    }
}

/// Docker's Go templates support printf on old engines that predate the json helper.
private enum GoQuotedString {
    static func decode(_ value: String) throws -> String {
        guard value.hasPrefix("\""), value.hasSuffix("\""), value.utf8.count <= 32768 else { throw ResourceMonitorError.invalidSample }
        let scalars = Array(value.unicodeScalars.dropFirst().dropLast())
        let simple: [Unicode.Scalar: Unicode.Scalar] = ["n": "\n", "r": "\r", "t": "\t", "\\": "\\", "\"": "\"", "a": "\u{7}", "b": "\u{8}", "f": "\u{c}", "v": "\u{b}"]
        var result = String.UnicodeScalarView()
        var position = 0
        while position < scalars.count {
            let next = scalars[position]; position += 1
            if next != "\\" { result.append(next); continue }
            guard position < scalars.count else { throw ResourceMonitorError.invalidSample }
            let escaped = scalars[position]; position += 1
            if let decoded = simple[escaped] { result.append(decoded); continue }
            let count = escaped == "x" ? 2 : escaped == "u" ? 4 : escaped == "U" ? 8 : 0
            guard count > 0, position + count <= scalars.count,
                  let code = UInt32(String(String.UnicodeScalarView(scalars[position..<(position + count)])), radix: 16),
                  let scalar = Unicode.Scalar(code) else { throw ResourceMonitorError.invalidSample }
            result.append(scalar); position += count
        }
        return String(result)
    }
}

public enum ComposeAction: String, CaseIterable, Sendable {
    case up, start, stop, restart, pull, down, logs, status, validate
    public var mutates: Bool { ![.logs, .status, .validate].contains(self) }
}

public enum DockerComposeCommand {
    public static let prefix = "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin; export PATH; LC_ALL=C; export LC_ALL\n"
    public static let inventory = prefix + #"""
        if ! command -v docker >/dev/null 2>&1; then printf 'DOCKLARK_COMPOSE\tdocker_missing\n'; exit 0; fi
        if docker compose version >/dev/null 2>&1; then mode=plugin
        elif command -v docker-compose >/dev/null 2>&1 && docker-compose version >/dev/null 2>&1; then mode=standalone
        else mode=missing; fi
        printf 'DOCKLARK_COMPOSE\t%s\n' "$mode"
        if [ "$mode" = plugin ]; then version=$(docker compose version --short 2>/dev/null)
        elif [ "$mode" = standalone ]; then version=$(docker-compose version --short 2>/dev/null)
        else version=''; fi
        printf 'DOCKLARK_COMPOSE_VERSION\t%s\n' "$version"
        ids=$(docker ps -aq --no-trunc) || { printf 'daemon\tunavailable\n'; exit 0; }
        printf 'daemon\tready\n'
        count=0; selected_ids=''
        for id in $ids; do
          case "$id" in *[!0-9a-f]*|'') exit 65;; esac
          count=$((count+1)); [ "$count" -le 512 ] || exit 75
          selected_ids="$selected_ids $id"

        done
        [ -z "$selected_ids" ] || docker inspect --format '{{$c := .}}{{with .Config.Labels}}{{with index . "com.docker.compose.project"}}service{{printf "\t%q\t%q\t%q\t%q" $c.Id $c.Name $c.Config.Image .}}{{with index $c.Config.Labels "com.docker.compose.service"}}{{printf "\t%q" .}}{{else}}{{printf "\t\"\""}}{{end}}{{with index $c.Config.Labels "com.docker.compose.project.working_dir"}}{{printf "\t%q" .}}{{else}}{{printf "\t\"\""}}{{end}}{{with index $c.Config.Labels "com.docker.compose.project.config_files"}}{{printf "\t%q" .}}{{else}}{{printf "\t\"\""}}{{end}}{{if $c.State.Paused}}{{printf "\tpaused"}}{{else if $c.State.Running}}{{printf "\trunning"}}{{else}}{{printf "\texited"}}{{end}}{{printf "\t%v" $c.State.ExitCode}}{{end}}{{end}}' $selected_ids || exit 78
        """#
    public static func run(_ action: ComposeAction, project: ComposeProject, cli: ComposeCLI, service: String? = nil) throws -> String {
        try project.validate()
        guard cli == .plugin || cli == .standalone else { throw ConfigurationError("Compose CLI 不可用 / Compose CLI unavailable") }
        if let service {
            guard !service.isEmpty, service.utf8.count <= 256,
                  service.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }), !service.hasPrefix("-") else { throw ResourceMonitorError.invalidTarget }
        }
        let base = cli.command + " -p " + ShellArgument.quote(project.name) + project.files.map { " -f " + ShellArgument.quote($0) }.joined()
        let options: String
        switch action {
        case .up: options = "up -d"
        case .start: options = "start"
        case .stop: options = "stop"
        case .restart: options = "restart"
        case .pull: options = "pull"
        case .down: options = "down"
        case .logs: options = "logs --no-color --tail 200 --timestamps"
        case .status: options = "ps"
        case .validate: options = "config --services"
        }
        let selection = action == .down || action == .validate ? "" : service.map { " " + ShellArgument.quote($0) } ?? ""
        let files = project.files.map { "[ -f " + ShellArgument.quote($0) + " ] || exit 66" }.joined(separator: "\n")
        return prefix + "cd " + ShellArgument.quote(project.directory) + " || exit 66\n" + files + "\n" + base + " " + options + selection + " 2>&1"
    }
}
