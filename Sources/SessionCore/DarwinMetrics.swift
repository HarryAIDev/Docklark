import Foundation

public enum RemoteMetricsPlatform: String, Sendable { case linux = "Linux", macOS = "macOS" }

/// Built-in macOS tools only, without sudo or installing an agent on the SSH server.
/// top's second sample covers a one-second interval rather than CPU time since boot.
public enum DarwinMetricsCommand {
    public static let marker = "DOCKLARK_METRICS_DARWIN_V1"
    public static let script = #"""
    LC_ALL=C; export LC_ALL
    PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
    host=$(/usr/sbin/sysctl -n kern.hostname) || exit 65
    cores=$(/usr/sbin/sysctl -n hw.logicalcpu) || exit 65
    mem=$(/usr/sbin/sysctl -n hw.memsize) || exit 65
    boot=$(/usr/sbin/sysctl -n kern.boottime) || exit 65
    swap=$(/usr/sbin/sysctl -n vm.swapusage) || exit 65
    load=$(/usr/sbin/sysctl -n vm.loadavg) || exit 65
    pages=$(/usr/bin/vm_stat) || exit 65
    cpu=$(/usr/bin/top -l 2 -s 1 -n 0) || exit 65
    now=$(/bin/date +%s) || exit 65
    printf '\nDOCKLARK_METRICS_DARWIN_V1\n'
    printf 'host %s\ncores %s\n' "$host" "$cores"
    printf '%s\n' "$boot" | awk -F '[=,]' -v now="$now" '
        { gsub(/[^0-9]/, "", $2); if ($2 == "" || (now + 0) < ($2 + 0)) exit 65
          printf "btime %s\nuptime %.0f\n", $2, now - $2 }
    ' || exit 65
    printf '%s\n' "$pages" | awk -v mem="$mem" '
        /page size of [0-9]+ bytes/ {
            match($0, /page size of [0-9]+ bytes/)
            page = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", page)
        }
        /^Pages active:/ { active=$NF; sub(/\.$/, "", active); a=(active ~ /^[0-9]+$/) }
        /^Pages wired down:/ { wired=$NF; sub(/\.$/, "", wired); w=(wired ~ /^[0-9]+$/) }
        /^Pages occupied by compressor:/ { compressed=$NF; sub(/\.$/, "", compressed); c=(compressed ~ /^[0-9]+$/) }
        END {
            if (page <= 0 || mem <= 0 || !a || !w || !c) exit 65
            total = int(mem / 1024); used = int((active + wired + compressed) * page / 1024)
            if (used < 0) exit 65; if (used > total) used=total
            printf "memoryTotalKiB %.0f\nmemoryUsedKiB %.0f\n", total, used
        }
    ' || exit 65
    printf '%s\n' "$swap" | awk '
        function kib(v, unit) {
            unit=substr(v,length(v)); sub(/[KMGT]$/, "", v)
            if (v !~ /^[0-9]+(\.[0-9]+)?$/) { bad=1; return 0 }
            if (unit=="K") return v
            if (unit=="M") return v*1024
            if (unit=="G") return v*1024*1024
            if (unit=="T") return v*1024*1024*1024
            bad=1; return 0
        }
        { for (i=1; i+2<=NF; i++) {
            if ($i=="total" && $(i+1)=="=") { total=kib($(i+2)); t=1 }
            if ($i=="used" && $(i+1)=="=") { used=kib($(i+2)); u=1 }
        } }
        END { if (bad || !t || !u) exit 65
              printf "swapTotalKiB %.0f\nswapUsedKiB %.0f\n", total, used }
    ' || exit 65
    printf '%s\n' "$load" | awk '{ gsub(/[{}]/, ""); if (NF!=3) exit 65; print "load", $1, $2, $3 }' || exit 65
    printf '%s\n' "$cpu" | awk '
        /^CPU usage:/ {
            samples++; found=0
            for (i=2; i<=NF; i++) if ($i ~ /^idle/) {
                idle=$(i-1); sub(/%$/, "", idle)
                if (idle ~ /^[0-9]+(\.[0-9]+)?$/ && (idle + 0)>=0 && (idle + 0)<=100) found=1
            }
        }
        END { if (samples<2 || !found) exit 65; printf "cpuPercent %.4f\n", 100-idle }
    ' || exit 65
    printf 'DOCKLARK_METRICS_END\n'
    """#
}

extension RemoteMetricsSample {
    static func parseDarwin(_ lines: [String]) throws -> Self {
        guard let start = lines.firstIndex(of: DarwinMetricsCommand.marker),
              let end = lines.firstIndex(of: "DOCKLARK_METRICS_END"), start < end,
              lines.filter({ $0 == DarwinMetricsCommand.marker }).count == 1,
              lines.filter({ $0 == "DOCKLARK_METRICS_END" }).count == 1,
              !lines.contains("DOCKLARK_METRICS_V1") else { throw ResourceMonitorError.invalidSample }
        var fields: [String: [Substring]] = [:]
        for line in lines[(start + 1)..<end] where !line.isEmpty {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let key = parts.first, fields[String(key)] == nil else { throw ResourceMonitorError.invalidSample }
            fields[String(key)] = Array(parts.dropFirst())
        }
        let expected: Set<String> = ["host", "btime", "cores", "uptime", "cpuPercent", "memoryTotalKiB",
                                     "memoryUsedKiB", "swapTotalKiB", "swapUsedKiB", "load"]
        guard Set(fields.keys) == expected else { throw ResourceMonitorError.invalidSample }
        func scalar(_ key: String) throws -> Substring {
            guard let values = fields[key], values.count == 1 else { throw ResourceMonitorError.invalidSample }
            return values[0]
        }
        func unsigned(_ key: String) throws -> UInt64 {
            let value = try scalar(key)
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = UInt64(value) else { throw ResourceMonitorError.invalidSample }
            return number
        }
        func decimal(_ value: Substring) throws -> Double {
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
                  let number = Double(value), number.isFinite, number >= 0 else { throw ResourceMonitorError.invalidSample }
            return number
        }
        let hostname = String(try scalar("host")), cores = try unsigned("cores")
        let memory = try unsigned("memoryTotalKiB"), used = try unsigned("memoryUsedKiB")
        let swap = try unsigned("swapTotalKiB"), swapped = try unsigned("swapUsedKiB")
        let cpu = try decimal(scalar("cpuPercent")), uptime = try decimal(scalar("uptime"))
        guard !hostname.isEmpty, hostname.utf8.count <= 253,
              !hostname.unicodeScalars.contains(where: { SSHEntryValidation.isControlScalar($0) }),
              (1...1_048_576).contains(cores), memory > 0, used <= memory,
              swapped <= swap, max(memory, swap) <= UInt64(Int64.max / 1024),
              cpu <= 100, uptime <= 1_000_000_000_000,
              let loads = fields["load"], loads.count == 3 else { throw ResourceMonitorError.invalidSample }
        var sample = Self(hostname: hostname, bootTime: try unsigned("btime"), cpuTicks: [], cpuCount: Int(cores),
                          memoryTotalKiB: memory, memoryUsedKiB: used, memoryIsEstimated: true,
                          swapTotalKiB: swap, swapUsedKiB: swapped, load: try loads.map(decimal), uptime: uptime)
        sample.platform = .macOS; sample.sampledCPUPercent = cpu
        sample.readExtensions(lines)
        return sample
    }
}
