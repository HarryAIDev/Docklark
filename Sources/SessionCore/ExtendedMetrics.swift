import Foundation

public enum MetricFormat {
    public static func rate(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        let units = ["B/s", "KiB/s", "MiB/s", "GiB/s", "TiB/s"]
        var number = value
        var index = 0
        while number >= 1024 && index < units.count - 1 {
            number /= 1024
            index += 1
        }
        return String(format: index == 0 ? "%.0f %@" : "%.1f %@", number, units[index])
    }
    public static func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0) } ?? "—" }
    public static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .binary)
    }
}

public struct NetworkInterfaceCounters: Equatable, Sendable {
    public let name: String
    public var received: UInt64
    public var sent: UInt64
    public var identity: String = ""
    public var addresses: [String] = []
    public init(name: String, received: UInt64, sent: UInt64, identity: String = "", addresses: [String] = []) {
        self.name = name
        self.received = received
        self.sent = sent
        self.identity = identity
        self.addresses = addresses
    }
}
public struct NetworkRate: Equatable, Sendable {
    public let received: Double
    public let sent: Double
    public init(received: Double, sent: Double) {
        self.received = received
        self.sent = sent
    }
}
public struct FilesystemUsage: Equatable, Sendable {
    public let device: String
    public let mount: String
    public let totalKiB: UInt64
    public let availableKiB: UInt64
    public let usedPercent: Double
    public var inodePercent: Double?
    public var fileSystemType: String? = nil
    public var usedKiB: UInt64? = nil
    public var isAuxiliary: Bool {
        let auxiliary = ["tmpfs", "devtmpfs", "overlay", "aufs", "shm", "udev", "proc", "sysfs", "cgroup", "cgroup2", "devfs", "autofs", "securityfs", "debugfs", "tracefs", "pstore", "fusectl", "configfs", "mqueue", "hugetlbfs"]
        return auxiliary.contains(fileSystemType ?? device) || mount.hasPrefix("/var/lib/docker/")
            || mount.hasPrefix("/snap/") || mount.hasPrefix("/dev/")
    }
}
public struct BlockDeviceCounters: Equatable, Sendable {
    public let name: String
    public let readBytes: UInt64
    public let writtenBytes: UInt64
    public var readOperations: UInt64? = nil
    public var writeOperations: UInt64? = nil
    public var readMilliseconds: UInt64? = nil
    public var writeMilliseconds: UInt64? = nil
}
public struct DiskActivity: Equatable, Sendable {
    public var operationsPerSecond: Double
    public var averageMilliseconds: Double?
    public var readOperationsPerSecond: Double? = nil
    public var writeOperationsPerSecond: Double? = nil
    public var readLatencyMilliseconds: Double? = nil
    public var writeLatencyMilliseconds: Double? = nil
}
extension RemoteMetricsSample {
    public func diskActivity(since previous: Self?) -> [String: DiskActivity] {
        guard let previous, hostname == previous.hostname, bootTime == previous.bootTime, platform == previous.platform, uptime > previous.uptime else { return [:] }
        var result: [String: DiskActivity] = [:]
        for device in blockDevices {
            guard let old = previous.blockDevices.first(where: { $0.name == device.name }),
                  let reads = device.readOperations, let oldReads = old.readOperations, reads >= oldReads,
                  let writes = device.writeOperations, let oldWrites = old.writeOperations, writes >= oldWrites,
                  let readTime = device.readMilliseconds, let oldReadTime = old.readMilliseconds, readTime >= oldReadTime,
                  let writeTime = device.writeMilliseconds, let oldWriteTime = old.writeMilliseconds, writeTime >= oldWriteTime else { continue }
            let operations = Double(reads - oldReads) + Double(writes - oldWrites)
            let milliseconds = Double(readTime - oldReadTime) + Double(writeTime - oldWriteTime)
            var activity = DiskActivity(operationsPerSecond: operations / (uptime - previous.uptime), averageMilliseconds: operations > 0 ? milliseconds / operations : nil)
            activity.readOperationsPerSecond = Double(reads - oldReads) / (uptime - previous.uptime)
            activity.writeOperationsPerSecond = Double(writes - oldWrites) / (uptime - previous.uptime)
            activity.readLatencyMilliseconds = reads > oldReads ? Double(readTime - oldReadTime) / Double(reads - oldReads) : nil
            activity.writeLatencyMilliseconds = writes > oldWrites ? Double(writeTime - oldWriteTime) / Double(writes - oldWrites) : nil
            result[device.name] = activity
        }
        return result
    }
}
public struct MetricsHistoryPoint: Equatable, Sendable {
    public let date: Date
    public let cpu: Double?
    public let memory: Double?
    public let received: Double?
    public let sent: Double?
    public var load: [Double] = []
    public init(date: Date, cpu: Double?, memory: Double?, received: Double?, sent: Double?, load: [Double] = []) {
        self.load = load
        self.date = date
        self.cpu = cpu
        self.memory = memory
        self.received = received
        self.sent = sent
    }
}
public struct MetricsHistory: Equatable, Sendable {
    public private(set) var points: [MetricsHistoryPoint] = []
    public init() {}
    public mutating func append(_ point: MetricsHistoryPoint) {
        points.append(point)
        points.removeAll { $0.date < point.date.addingTimeInterval(-900) }
        if points.count > 900 { points.removeFirst(points.count - 900) }
    }
    public mutating func reset() { points.removeAll() }
}

extension RemoteMetricsSample {
    public mutating func readFilesystemExtension(_ text: String) {
        readExtensions(text.components(separatedBy: .newlines))
    }
    public func networkRates(since previous: Self?) -> [String: NetworkRate] {
        guard let previous, previous.platform == platform, previous.hostname == hostname,
            previous.bootTime == bootTime, uptime > previous.uptime
        else { return [:] }
        let interval = uptime - previous.uptime
        guard interval.isFinite, interval > 0 else { return [:] }
        var result: [String: NetworkRate] = [:]
        for next in networkInterfaces {
            guard
                let old = previous.networkInterfaces.first(where: {
                    $0.name == next.name && $0.identity == next.identity
                }),
                next.received >= old.received, next.sent >= old.sent
            else { continue }
            result[next.name] = NetworkRate(
                received: Double(next.received - old.received) / interval,
                sent: Double(next.sent - old.sent) / interval)
        }
        return result
    }
    public func cpuBreakdown(since previous: Self?) -> [Double]? {
        guard platform == .linux, let previous, cpuPercent(since: previous) != nil else { return nil }
        let differences = zip(cpuTicks, previous.cpuTicks).map { Double($0 - $1) }
        let total = differences.reduce(0, +)
        return total > 0
            ? [differences[0] + differences[1], differences[2], differences[4]].map { 100 * $0 / total } : nil
    }
    public func detailedCPUBreakdown(since previous: Self?) -> [Double]? {
        guard platform == .linux, let previous, cpuPercent(since: previous) != nil, cpuTicks.count >= 8, previous.cpuTicks.count >= 8 else { return nil }
        let delta = zip(cpuTicks, previous.cpuTicks).map { Double($0 - $1) }, total = zip(cpuTicks, previous.cpuTicks).reduce(0.0) { $0 + Double($1.0 - $1.1) }
        return total > 0 ? [0, 2, 1, 4, 7].map { delta[$0] / total * 100 } : nil
    }
    mutating func readExtensions(_ lines: [String]) {
        guard let begin = lines.firstIndex(of: "DOCKLARK_EXT_V1"),
            let end = lines[begin...].firstIndex(of: "DOCKLARK_EXT_END"), begin < end
        else { return }
        var names = Set<String>()
        for line in lines[(begin + 1)..<end] {
            let f = line.components(separatedBy: "\t")
            if f.count == 3, f[0] == "fstype", f[2].utf8.count <= 64,
                let i = filesystems.firstIndex(where: { $0.mount == f[1] }) {
                filesystems[i].fileSystemType = f[2]
            }
            guard let key = f.first else { continue }
            if key == "system", f.count == 2, f[1].utf8.count < 256 { systemName = f[1] }
            if key == "cpumodel", f.count == 2, f[1].utf8.count < 256 { cpuModel = f[1] }
            if key == "fsused", f.count == 3, let used = UInt64(f[2]), let i = filesystems.firstIndex(where: { $0.mount == f[1] }), used <= filesystems[i].totalKiB { filesystems[i].usedKiB = used }
            if key == "net", f.count == 5, f[1].utf8.count <= 128, names.insert(f[1]).inserted,
                let rx = UInt64(f[2]), let tx = UInt64(f[3]), networkInterfaces.count < 128
            {
                networkInterfaces.append(.init(name: f[1], received: rx, sent: tx, identity: f[4]))
            } else if key == "addr", f.count == 3, f[2].count < 256,
                let index = networkInterfaces.firstIndex(where: { $0.name == f[1] })
            {
                networkInterfaces[index].addresses.append(f[2])
            } else if key == "route", f.count == 2 {
                defaultInterface = f[1]
            } else if key == "fs", f.count == 7, filesystems.count < 128,
                let total = UInt64(f[2]), total > 0, total <= UInt64.max / 1024, let free = UInt64(f[3]),
                let percent = Double(f[4]), percent.isFinite, (0...100).contains(percent)
            {
                filesystems.append(
                    .init(
                        device: f[1], mount: f[6], totalKiB: total, availableKiB: min(total, free),
                        usedPercent: percent,
                        inodePercent: Double(f[5]).flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil }))
            } else if key == "block", (f.count == 4 || f.count == 8), blockDevices.count < 128,
                let read = UInt64(f[2]), let write = UInt64(f[3])
            {
                var device = BlockDeviceCounters(name: f[1], readBytes: read, writtenBytes: write)
                if f.count == 8 { device.readOperations = UInt64(f[4]); device.writeOperations = UInt64(f[5]); device.readMilliseconds = UInt64(f[6]); device.writeMilliseconds = UInt64(f[7]) }
                blockDevices.append(device)
            } else if key == "core", f.count >= 6, perCoreTicks.count < 256 {
                let ticks = f.dropFirst(2).compactMap(UInt64.init)
                if ticks.count == f.count - 2 { perCoreTicks[f[1]] = Array(ticks.prefix(8)) }
            } else if key == "temperature", f.count == 2, let value = Double(f[1]), value.isFinite,
                (-30...150).contains(value)
            {
                temperatureCelsius = value
            }
        }
        for line in lines[(begin + 1)..<end] {
            let f = line.components(separatedBy: "\t")
            if f.count == 3, f[0] == "index", let i = networkInterfaces.firstIndex(where: { $0.name == f[1] }) {
                networkInterfaces[i].identity = f[2]
            }
            if f.count == 3, f[0] == "inode", let i = filesystems.firstIndex(where: { $0.mount == f[1] }),
                let value = Double(f[2]), value.isFinite, (0...100).contains(value)
            {
                filesystems[i].inodePercent = value
            }
        }
    }
}

/// Optional metrics must never make the established CPU/memory sample invalid.
/// No sudo, installs, dotfile changes or remote temporary files.
public enum ExtendedMetricsCommand {
    public static let linux = #"""
        printf 'DOCKLARK_EXT_V1\n'
        awk -F= '$1=="PRETTY_NAME"{v=substr($0,index($0,"=")+1);gsub(/^"|"$/,"",v);gsub(/[\t\r]/," ",v);printf "system\t%.240s\n",v;exit}' /etc/os-release 2>/dev/null
        awk -F: '/^(model name|Hardware|Processor)[ \t]*:/{v=$2;sub(/^[ \t]+/,"",v);gsub(/[\t\r]/," ",v);printf "cpumodel\t%.240s\n",v;exit}' /proc/cpuinfo 2>/dev/null
        awk -F '[: ]+' 'NR>2 && NR<=130 {n=$1; i=2; if(n==""){n=$2;i=3} if(n!="") printf "net\t%s\t%s\t%s\t\n",n,$i,$(i+8)}' /proc/net/dev 2>/dev/null
        for p in /sys/class/net/*/ifindex; do
          [ -r "$p" ] || continue
          n=${p%/ifindex}; n=${n##*/}; IFS= read -r idx < "$p"
          printf 'index\t%s\t%s\n' "$n" "$idx"
        done
        awk 'NR>1 && $2=="00000000" && $4 ~ /[13579bBdDfF]$/ {if(!found || $7+0<metric){dev=$1;metric=$7+0;found=1}} END{if(found)printf "route\t%s\n",dev}' /proc/net/route 2>/dev/null
        if command -v ip >/dev/null 2>&1; then
          ip -o addr show 2>/dev/null | awk 'NR<=256 && ($3=="inet" || $3=="inet6") {sub(/@.*/,"",$2);printf "addr\t%s\t%s\n",$2,$4}'
        fi
        awk '/^cpu[0-9]+ / && count++<128 {printf "core\t%s",$1;for(i=2;i<=9;i++)printf "\t%s",$i;printf "\n"}' /proc/stat 2>/dev/null
        temperature_found=0
        for p in /sys/class/thermal/thermal_zone*/temp; do
          [ -r "$p" ] && [ -r "${p%/temp}/type" ] || continue
          IFS= read -r sensor < "${p%/temp}/type"
          case "$sensor" in x86_pkg_temp|*cpu*|*CPU*|*soc*|*SoC*) ;; *) continue;; esac
          awk '{if($1>0 && $1<150000)printf "temperature\t%.1f\n",$1/1000}' "$p" 2>/dev/null
          temperature_found=1; break
        done
        if [ "$temperature_found" = 0 ]; then
          for d in /sys/class/hwmon/hwmon*; do
            [ -r "$d/name" ] && [ -r "$d/temp1_input" ] || continue
            IFS= read -r sensor < "$d/name"
            case "$sensor" in coretemp|k10temp) ;; *) continue;; esac
            awk '{if($1>0 && $1<150000)printf "temperature\t%.1f\n",$1/1000}' "$d/temp1_input" 2>/dev/null
            break
          done
        fi
        awk '$3 !~ /^(loop|ram|sr|fd)/ && count++<128 {printf "block\t%s\t%.0f\t%.0f\t%s\t%s\t%s\t%s\n",$3,$6*512,$10*512,$4,$8,$7,$11}' /proc/diskstats 2>/dev/null
        printf 'DOCKLARK_EXT_END\n'
        """#
    public static let darwin = #"""
        printf 'DOCKLARK_EXT_V1\n'
        printf 'system\tmacOS %s\n' "$(sw_vers -productVersion 2>/dev/null)"
        printf 'cpumodel\t%s\n' "$(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
        /usr/sbin/netstat -ibn 2>/dev/null | awk 'NR==1{for(i=1;i<=NF;i++){if($i=="Ibytes")rx=i;if($i=="Obytes")tx=i}columns=NF} $3 ~ /^<Link/ && rx && tx && !seen[$1]++ {printf "net\t%s\t%s\t%s\t%s\n",$1,$(rx+NF-columns),$(tx+NF-columns),$3}'
        /sbin/route -n get default 2>/dev/null | awk '/interface:/{printf "route\t%s\n",$2}'
        /sbin/ifconfig 2>/dev/null | awk '/^[a-zA-Z0-9]/{n=$1;sub(/:$/,"",n)} $1=="inet" || $1=="inet6"{printf "addr\t%s\t%s\n",n,$2}'
        printf 'DOCKLARK_EXT_END\n'
        """#
    public static let filesystems = #"""
        LC_ALL=C; export LC_ALL; PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
        printf 'DOCKLARK_EXT_V1\n'
        df -Pk -l 2>/dev/null | awk 'NR>1 && NF>=6 {p=$5;sub(/%$/,"",p);m=$6;for(i=7;i<=NF;i++)m=m " " $i;printf "fs\t%s\t%s\t%s\t%s\t-\t%s\n",$1,$2,$4,p,m;printf "fsused\t%s\t%s\n",m,$3}'
        if [ "$(uname -s)" = Darwin ]; then
          mount | awk '{s=$0;sub(/^[^ ]* on /,"",s);n=match(s,/ \([^()]*\)$/);if(n){m=substr(s,1,n-1);t=substr(s,n+2);sub(/[,) ].*$/,"",t);printf "fstype\t%s\t%s\n",m,t}}'
          df -Pi -l 2>/dev/null | awk 'NR>1 && NF>=9 {p=$8;sub(/%$/,"",p);m=$9;for(i=10;i<=NF;i++)m=m " " $i;printf "inode\t%s\t%s\n",m,p}'
        else
          df -PTk -l 2>/dev/null | awk 'NR>1 && NF>=7 {m=$7;for(i=8;i<=NF;i++)m=m " " $i;printf "fstype\t%s\t%s\n",m,$2}'
          df -Pi -l 2>/dev/null | awk 'NR>1 && NF>=6 {p=$5;sub(/%$/,"",p);m=$6;for(i=7;i<=NF;i++)m=m " " $i;printf "inode\t%s\t%s\n",m,p}'
        fi
        printf 'DOCKLARK_EXT_END\n'
        """#
}
