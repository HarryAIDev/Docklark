import Foundation

public enum ShellArgument {
    public static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

public struct RemoteProcessEntry: Equatable, Sendable {
    public let pid: Int
    public let start: String
    public let user: String
    public let cpu: Double
    public let memoryKiB: UInt64
    public let command: String
    public static func parse(_ data: Data) throws -> [Self] {
        guard data.count <= 1024 * 1024, let text = String(data: data, encoding: .utf8) else {
            throw ResourceMonitorError.invalidSample
        }
        let lines = text.split(separator: "\n")
        guard !lines.isEmpty else { throw ResourceMonitorError.unavailable("进程通道未返回有效数据；不能作为空进程列表。") }
        return try lines.prefix(1000).map { line in
            let f = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false)
            guard f.count == 6, let pid = Int(f[0]), pid > 0, pid <= Int32.max, let cpu = Double(f[3]), cpu.isFinite,
                cpu >= 0,
                let memory = UInt64(f[4]), memory <= UInt64.max / 1024, !f[1].isEmpty
            else { throw ResourceMonitorError.unavailable("进程响应格式不正确；未显示不完整的进程列表。") }
            return Self(
                pid: pid, start: String(f[1]), user: String(f[2]), cpu: cpu, memoryKiB: memory, command: String(f[5]))
        }
    }
}

public struct RemoteContainer: Equatable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    public let state: String
    public let ports: String
    public static func validID(_ id: String) -> Bool {
        id.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    public static func parse(_ data: Data) throws -> [Self] {
        struct Record: Decodable {
            let Id: String
            let Name: String
            let Config: Configuration
            let State: Status
            let NetworkSettings: Network?
            struct Configuration: Decodable { let Image: String }
            struct Status: Decodable {
                let Status: String?
                let Running: Bool
            }
            struct Network: Decodable { let Ports: [String: [Binding]?]? }
            struct Binding: Decodable {
                let HostIp: String
                let HostPort: String
            }
        }
        guard data.count <= 2 * 1024 * 1024 else { throw ResourceMonitorError.outputLimit }
        let records: [Record]
        do { records = try JSONDecoder().decode([Record].self, from: data) }
        catch { throw ResourceMonitorError.unavailable("容器通道返回了无效数据；这不代表目标机器没有容器。") }
        return try records.prefix(256).map { r in
            guard validID(r.Id) else { throw ResourceMonitorError.unavailable("容器响应包含无效标识；未显示不完整的容器列表。") }
            let ports = (r.NetworkSettings?.Ports ?? [:]).sorted { $0.key < $1.key }.flatMap { port, bindings in
                (bindings ?? []).map { "\($0.HostIp):\($0.HostPort) → \(port)" }
            }.joined(separator: ", ")
            return Self(
                id: r.Id, name: String(r.Name.drop(while: { $0 == "/" })), image: r.Config.Image,
                state: r.State.Status ?? (r.State.Running ? "running" : "exited"), ports: ports)
        }
    }
}

public struct RemoteContainerStatistic: Decodable, Equatable, Sendable {
    public let id: String
    public let cpu: String
    public let memory: String
    private enum CodingKeys: String, CodingKey { case id = "ID", cpu = "CPUPerc", memory = "MemUsage" }
    public static func parse(_ data: Data) throws -> [Self] {
        guard data.count <= 1024 * 1024, let text = String(data: data, encoding: .utf8) else { throw ResourceMonitorError.outputLimit }
        do {
            return try text.split(separator: "\n").prefix(256).map { line in
                let value = try JSONDecoder().decode(Self.self, from: Data(line.utf8))
                guard (12...64).contains(value.id.count), value.id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      !value.cpu.isEmpty, !value.memory.isEmpty else { throw ResourceMonitorError.invalidSample }
                return value
            }
        } catch { throw ResourceMonitorError.unavailable("容器实时指标响应格式无效；容器列表仍可查看。") }
    }
}

public enum RemoteToolCommand {
    public static let processes = #"""
        LC_ALL=C; export LC_ALL; PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
        if [ "$(uname -s)" = Linux ]; then
          ps -e -o pid= -o user= -o pcpu= -o rss= -o args= --sort=-pcpu | awk 'NR<=1000 {p=$1;f="/proc/"p"/stat";if((getline s < f)>0){sub(/^.*\) /,"",s);split(s,a," ");printf "%s\t%s\t%s\t%s\t%s\t",p,a[20],$2,$3,$4;for(i=5;i<=NF;i++)printf "%s%s",(i==5?"":" "),$i;printf "\n"}close(f)}'
        else
          ps -r -ax -o pid= -o user= -o pcpu= -o rss= -o lstart= -o command= | awk 'NR<=1000 {printf "%s\t%s %s %s %s %s\t%s\t%s\t%s\t",$1,$5,$6,$7,$8,$9,$2,$3,$4;for(i=10;i<=NF;i++)printf "%s%s",(i==10?"":" "),$i;printf "\n"}'
        fi
        """#
    public static func terminate(_ entry: RemoteProcessEntry) throws -> String {
        guard entry.pid > 1, entry.start.utf8.count < 128,
            !entry.start.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ResourceMonitorError.invalidTarget }
        return #"""
            LC_ALL=C; export LC_ALL
            if [ "$(uname -s)" = Linux ]; then
              start=$(awk '{sub(/^.*\) /,"");split($0,a," ");print a[20]}' /proc/\#(entry.pid)/stat) || exit 66
            else
              start=$(ps -p \#(entry.pid) -o lstart= | awk '{$1=$1;print}') || exit 66
            fi
            [ "$start" = \#(ShellArgument.quote(entry.start)) ] || exit 66
            kill -TERM \#(entry.pid)
            """#
    }
    public static let containers = #"""
        PATH=/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin; export PATH
        command -v docker >/dev/null 2>&1 || exit 69
        ids=$(docker ps -aq --no-trunc 2>&1) || {
          case "$ids" in *'permission denied'*|*'Permission denied'*) exit 77;;
            *'Cannot connect'*|*'Is the docker daemon running'*) exit 79;;
            *) exit 80;; esac
        }
        [ -n "$ids" ] || { printf '[]'; exit 0; }
        selected=''; count=0
        for id in $ids; do
          case "$id" in *[!0-9a-f]*|'') exit 65;; esac
          count=$((count+1)); [ "$count" -le 256 ] || break
          selected="$selected $id"
        done
        format='{"Id":{{json .Id}},"Name":{{json .Name}},"Config":{"Image":{{json .Config.Image}}},"State":{"Running":{{json .State.Running}},"Status":{{if .State.Paused}}"paused"{{else if .State.Restarting}}"restarting"{{else if .State.Running}}"running"{{else}}"exited"{{end}}},"NetworkSettings":{"Ports":{{json .NetworkSettings.Ports}}}}'
        records=$(docker inspect --format "$format" $selected) || exit 78
        printf '%s\n' "$records" | awk 'BEGIN{printf "["} {if(NR>1)printf ",";printf "%s",$0} END{printf "]"}'
        """#
    public static let containerStats =
        "PATH=/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin; export PATH; docker stats --no-stream --format '{{json .}}'"
    public static func container(_ id: String, action: String) throws -> String {
        guard RemoteContainer.validID(id), ["start", "stop", "restart", "logs", "shell"].contains(action) else {
            throw ResourceMonitorError.invalidTarget
        }
        let prefix = "PATH=/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin; export PATH; "
        if action == "logs" { return prefix + "docker logs --tail 200 --timestamps " + id + " 2>&1" }
        if action == "shell" { return prefix + "docker exec -it " + id + " sh" }
        return prefix + "docker " + action + " " + id
    }
}

@MainActor
public enum RemoteToolExecutor {
    /// Cancellation terminates only the auxiliary child, never its authenticated master.
    @discardableResult
    public static func run(
        target: RemoteMonitorTarget, command: String, timeout: TimeInterval = 8,
        maximumBytes: Int = 1024 * 1024,
        onOutput: ((Data) -> Void)? = nil,
        completion: @escaping (Result<Data, ResourceMonitorError>) -> Void
    ) -> () -> Void {
        if target.interactiveAsset != nil || !target.nestedHops.isEmpty {
            return InteractiveAssetChannel.run(target: target, command: command, timeout: timeout,
                                               maximumBytes: maximumBytes, onOutput: onOutput, completion: completion)
        }
        let process = MonitorProcess(
            executable: "/usr/bin/ssh", arguments: target.arguments(command: command),
            timeout: timeout, maximumBytes: maximumBytes, onOutput: onOutput, completion: { result in
                // Deliver launch failures after callers have installed their cancellation handle.
                DispatchQueue.main.async { completion(result) }
            })
        return { process.cancel() }
    }
    public static func forwarding(
        target: RemoteMonitorTarget, rule: SSHPortForward, start: Bool,
        completion: @escaping (Result<Data, ResourceMonitorError>) -> Void
    ) -> () -> Void {
        let base = Array(target.arguments.dropLast())
        // Place control options before the destination, preserving fail-closed reuse.
        guard let separator = base.firstIndex(of: "--") else {
            completion(.failure(.invalidTarget))
            return {}
        }
        var args = Array(base.prefix(separator)).map { $0 == "ClearAllForwardings=yes" ? "ClearAllForwardings=no" : $0 }
        args += ["-O", start ? "forward" : "cancel", rule.kind.flag, rule.specification, "--", target.host]
        let process = MonitorProcess(executable: "/usr/bin/ssh", arguments: args, completion: completion)
        return { process.cancel() }
    }
}
