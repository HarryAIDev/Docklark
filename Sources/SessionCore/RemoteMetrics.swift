import Foundation

public enum ResourceMonitorError: Error, LocalizedError, Equatable, Sendable {
    case invalidTarget, invalidSample, outputLimit, timeout, cancelled, launchFailed, commandFailed(Int32)
    case unavailable(String)
    public var errorDescription: String? {
        switch self {
        case .invalidTarget: L10n.text("remote_metrics.invalid_monitoring_target")
        case .invalidSample: L10n.text("remote_metrics.no_valid_linux_macos_resource_data_received_check_the")
        case .outputLimit: L10n.text("remote_metrics.the_monitoring_response_exceeded_the_limit_collection_was_stopped")
        case .timeout: L10n.text("remote_metrics.resource_monitoring_timed_out_the_terminal_connection_is_unaffected")
        case .cancelled: L10n.text("remote_metrics.resource_monitoring_was_canceled")
        case .launchFailed: L10n.text("remote_metrics.unable_to_start_the_system_ssh_monitoring_process")
        case .commandFailed: L10n.text("remote_metrics.the_dedicated_monitoring_channel_is_unavailable_check_that_the")
        case .unavailable(let message): message
        }
    }
}

/// One bounded, read-only command on a separate SSH channel. No terminal input, sudo,
/// remote installation, Python dependency, background daemon or remote temporary file.
public enum RemoteMetricsCommand {
    public static let maximumBytes = 64 * 1024
    public static let linuxScript = #"""
    LC_ALL=C; export LC_ALL
    PATH=/usr/bin:/bin; export PATH
    for f in /proc/stat /proc/meminfo /proc/loadavg /proc/uptime /proc/sys/kernel/hostname; do
        [ -r "$f" ] || exit 65
    done
    command -v awk >/dev/null 2>&1 || exit 65
    printf '\nDOCKLARK_METRICS_V1\n'
    IFS= read -r host < /proc/sys/kernel/hostname
    printf 'host %s\n' "$host"
    awk '
        FILENAME == "/proc/stat" {
            if ($1 == "cpu" || $1 == "btime") print
            if ($1 ~ /^cpu[0-9]+$/) cores++
            next
        }
        FILENAME == "/proc/meminfo" {
            if ($1 ~ /^(MemTotal|MemFree|MemAvailable|Buffers|Cached|SReclaimable|Shmem|SwapTotal|SwapFree):$/) print
            next
        }
        FILENAME == "/proc/loadavg" { print "load", $1, $2, $3; next }
        FILENAME == "/proc/uptime" { print "uptime", $1; next }
        END { print "cores", cores + 0 }
    ' /proc/stat /proc/meminfo /proc/loadavg /proc/uptime || exit 65
    printf 'DOCKLARK_METRICS_END\n'
    """#
    public static var script: String {
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH\nLC_ALL=C; export LC_ALL\ncase $(uname -s) in\nLinux)\n" + linuxScript + "\n" + ExtendedMetricsCommand.linux + "\n;;\nDarwin)\n" + DarwinMetricsCommand.script + "\n" + ExtendedMetricsCommand.darwin + "\n;;\n*) exit 65;;\nesac"
    }
    public static var remoteCommand: String {
        "sh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    public static func masterOptions(socketPath: String) -> [String] {
        // Resource monitoring is optional: an invalid local socket must never
        // prevent the primary SSH login or fall back to another control master.
        guard SSHControlPath.isSafeForMultiplexing(socketPath) else {
            return ["-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no"]
        }
        return ["-o", "ControlMaster=yes", "-o", "ControlPath=\(socketPath)", "-o", "ControlPersist=no"]
    }
}

/// A generation-specific, app-owned control socket. Never reuse a socket from another
/// tab, a new connection, ~/.ssh/config or an interactive jump-server asset selection.
public struct RemoteMonitorTarget: Equatable, Sendable {
    public let generation: UUID
    public let socketPath: String
    public let host: String
    public let port: Int
    public let username: String
    public var interactiveAsset: SSHAssetEndpoint? = nil
    public var nestedHops: [NestedSSHHop] = []
    public var endpointLabel: String { nestedHops.last?.label ?? interactiveAsset?.label ?? "\(username)@\(host):\(port)" }
    public init(generation: UUID, socketPath: String, host: String, port: Int, username: String) throws {
        let validation = SSHEntryValidation(socketPath: socketPath, host: host, port: port, username: username)
        validation.record(consumer: .monitor, generation: generation)
        guard validation.isValid else { throw ResourceMonitorError.invalidTarget }
        self.generation = generation; self.socketPath = socketPath
        self.host = host; self.port = port; self.username = username
    }
    public func routedCommand(_ command: String, interactive: Bool = false) -> String {
        nestedHops.reversed().reduce("sh -c " + ShellArgument.quote(command)) { $1.wrap($0, interactive: interactive) }
    }
    public func arguments(command: String, interactive: Bool = false) -> [String] {
        Array(arguments.dropLast()) + [routedCommand(command, interactive: interactive)]
    }
    public var arguments: [String] {
        // OpenSSH normally falls back to a new TCP connection when multiplexing fails.
        // A fixed failing proxy makes this request fail closed: never reauthenticate,
        // prompt for credentials, consult local SSH config, or reach a different host.
        ["-F", "/dev/null", "-S", socketPath, "-T", "-o", "ControlMaster=no",
         "-o", "ControlPersist=no", "-o", "ProxyCommand=/usr/bin/false",
         "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
         "-o", "RequestTTY=no", "-o", "ClearAllForwardings=yes",
         "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no",
         "-o", "ConnectTimeout=5", "-o", "ConnectionAttempts=1", "-o", "LogLevel=ERROR",
         "-p", String(port), "-l", username, "--", host, RemoteMetricsCommand.remoteCommand]
    }
}

public struct RemoteMetricsSample: Equatable, Sendable {
    public let hostname: String
    public let bootTime: UInt64
    public let cpuTicks: [UInt64]
    public let cpuCount: Int
    public let memoryTotalKiB: UInt64
    public let memoryUsedKiB: UInt64
    public let memoryIsEstimated: Bool
    public let swapTotalKiB: UInt64
    public let swapUsedKiB: UInt64
    public let load: [Double]
    public let uptime: TimeInterval
    public var platform: RemoteMetricsPlatform = .linux
    public var sampledCPUPercent: Double? = nil
    public var networkInterfaces: [NetworkInterfaceCounters] = []
    public var defaultInterface: String? = nil
    public var filesystems: [FilesystemUsage] = []
    public var blockDevices: [BlockDeviceCounters] = []
    public var perCoreTicks: [String: [UInt64]] = [:]
    public var temperatureCelsius: Double? = nil
    public var memoryFreeKiB: UInt64? = nil
    public var memoryCacheKiB: UInt64? = nil
    public var systemName: String? = nil
    public var cpuModel: String? = nil
    public var memoryPercent: Double { 100 * Double(memoryUsedKiB) / Double(memoryTotalKiB) }
    public var swapPercent: Double? { swapTotalKiB == 0 ? nil : 100 * Double(swapUsedKiB) / Double(swapTotalKiB) }

    public static func parse(_ data: Data) throws -> Self {
        guard data.count <= RemoteMetricsCommand.maximumBytes,
              let text = String(data: data, encoding: .utf8) else { throw ResourceMonitorError.invalidSample }
        let lines = text.components(separatedBy: .newlines)
        if lines.contains(DarwinMetricsCommand.marker) { return try parseDarwin(lines) }
        guard let begin = lines.firstIndex(of: "DOCKLARK_METRICS_V1"),
              let end = lines.firstIndex(of: "DOCKLARK_METRICS_END"), begin < end,
              lines.filter({ $0 == "DOCKLARK_METRICS_V1" }).count == 1,
              lines.filter({ $0 == "DOCKLARK_METRICS_END" }).count == 1 else { throw ResourceMonitorError.invalidSample }
        var fields: [String: [Substring]] = [:]
        for line in lines[(begin + 1)..<end] where !line.isEmpty {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let name = parts.first, fields[String(name)] == nil else { throw ResourceMonitorError.invalidSample }
            fields[String(name)] = Array(parts.dropFirst())
        }
        func unsigned(_ value: Substring?) throws -> UInt64 {
            guard let value, !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = UInt64(value) else { throw ResourceMonitorError.invalidSample }
            return number
        }
        func integer(_ key: String) throws -> UInt64 {
            guard fields[key]?.count == 1 else { throw ResourceMonitorError.invalidSample }
            return try unsigned(fields[key]?.first)
        }
        func memory(_ key: String, optional: Bool = false) throws -> UInt64 {
            guard let parts = fields[key] else {
                if optional { return 0 }; throw ResourceMonitorError.invalidSample
            }
            guard parts.count == 2, parts[1] == "kB" else { throw ResourceMonitorError.invalidSample }
            let number = try unsigned(parts[0])
            guard number <= UInt64(Int64.max / 1024) else { throw ResourceMonitorError.invalidSample }
            return number
        }
        func decimal(_ value: Substring) throws -> Double {
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
                  let number = Double(value), number.isFinite, number >= 0 else { throw ResourceMonitorError.invalidSample }
            return number
        }
        guard let hostParts = fields["host"], hostParts.count == 1 else { throw ResourceMonitorError.invalidSample }
        let hostname = String(hostParts[0])
        guard !hostname.isEmpty, hostname.utf8.count <= 253,
              !hostname.unicodeScalars.contains(where: { SSHEntryValidation.isControlScalar($0) }),
              let ticks = fields["cpu"], (4...10).contains(ticks.count),
              let loads = fields["load"], loads.count == 3,
              let up = fields["uptime"], up.count == 1 else { throw ResourceMonitorError.invalidSample }
        let cores = try integer("cores")
        guard (1...1_048_576).contains(cores) else { throw ResourceMonitorError.invalidSample }
        // user/nice already include guest/guest_nice; do not double-count those fields.
        var cpu = try ticks.prefix(8).map { try unsigned($0) }
        while cpu.count < 8 { cpu.append(0) }
        let total = try memory("MemTotal:")
        let swap = try memory("SwapTotal:"), swapFree = try memory("SwapFree:")
        guard total > 0, swapFree <= swap else { throw ResourceMonitorError.invalidSample }
        let available: UInt64
        let estimated = fields["MemAvailable:"] == nil
        if estimated {
            // Approximation for kernels without MemAvailable, explicitly labelled in UI.
            let free = try memory("MemFree:")
            let cached = try ["Buffers:", "Cached:", "SReclaimable:"].map { try memory($0, optional: true) }
            let shmem = try memory("Shmem:", optional: true)
            let reclaimable = cached.reduce(Double(free)) { $0 + Double($1) } - Double(shmem)
            available = UInt64(max(0, min(Double(total), reclaimable)))
        } else {
            available = try memory("MemAvailable:")
            guard available <= total else { throw ResourceMonitorError.invalidSample }
        }
        let uptime = try decimal(up[0])
        guard uptime <= 1_000_000_000_000 else { throw ResourceMonitorError.invalidSample }
        var sample = Self(hostname: hostname, bootTime: try integer("btime"), cpuTicks: cpu, cpuCount: Int(cores),
                    memoryTotalKiB: total, memoryUsedKiB: total - available, memoryIsEstimated: estimated,
                    swapTotalKiB: swap, swapUsedKiB: swap - swapFree, load: try loads.map(decimal), uptime: uptime)
        if fields["MemFree:"] != nil {
            let free = try memory("MemFree:"); sample.memoryFreeKiB = free <= total ? free : nil
        }
        let cache = try ["Buffers:", "Cached:", "SReclaimable:"].map { try memory($0, optional: true) }.reduce(0.0) { $0 + Double($1) }
        let shared = try memory("Shmem:", optional: true)
        if ["Buffers:", "Cached:", "SReclaimable:"].contains(where: { fields[$0] != nil }) { sample.memoryCacheKiB = UInt64(max(0, min(Double(total), cache - Double(shared)))) }
        sample.readExtensions(lines)
        return sample
    }
    public func cpuPercent(since previous: Self?) -> Double? {
        if platform == .macOS { return sampledCPUPercent }
        guard previous?.platform == .linux else { return nil }
        guard let previous, hostname == previous.hostname, bootTime == previous.bootTime,
              cpuCount == previous.cpuCount, uptime > previous.uptime else { return nil }
        var deltas: [Double] = []
        for (next, old) in zip(cpuTicks, previous.cpuTicks) {
            // Reboot, counter reset/hotplug and decreasing iowait need a new baseline.
            guard next >= old else { return nil }; deltas.append(Double(next - old))
        }
        let total = deltas.reduce(0, +)
        guard total > 0, deltas.count == 8 else { return nil }
        return max(0, min(100, 100 * (total - deltas[3] - deltas[4]) / total))
    }
    public var uptimeLabel: String {
        let minutes = Int(uptime / 60), hours = minutes / 60, days = hours / 24
        return days > 0 ? L10n.text("remote_metrics.d_h", "\(days)", "\(hours % 24)") : L10n.text("remote_metrics.h_m", "\(hours)", "\(minutes % 60)")
    }
}
