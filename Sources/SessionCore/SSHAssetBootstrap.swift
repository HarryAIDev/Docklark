import Foundation

/// Shared by background collection and container terminals. Input is sent only
/// into their own channel; no shell command is sent before an exact asset event.
public struct SSHAssetBootstrap: Sendable {
    public let asset: SSHAssetEndpoint
    public private(set) var identity: [String]?
    private var route = TerminalTargetRoute()
    private var menu = Data()
    private var selected = false
    private var capture: AITerminalCapture?
    public init(asset: SSHAssetEndpoint) { self.asset = asset }
    /// Returns bytes to send to this auxiliary channel, never the source PTY.
    public mutating func consume(_ data: Data) throws -> String? {
        if capture != nil {
            _ = capture?.consume(data)
            guard let result = capture?.result else { return nil }
            let fields = result.output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
            guard result.exitCode == 0, !result.truncated, fields.count == 4,
                  fields[1] == asset.username, (fields[2].split(separator: " ").contains(Substring(asset.host)) || fields[0] == asset.host),
                  !fields[0].isEmpty, !fields[3].isEmpty else {
                throw ResourceMonitorError.unavailable("目标身份校验失败：独立通道的用户或内网地址与所选资产不符，未采集或执行操作。")
            }
            identity = fields; capture = nil
            return nil
        }
        guard identity == nil else { return nil }
        route.consume(data)
        if !selected {
            menu.append(data)
            guard menu.count <= 16384 else { throw ResourceMonitorError.outputLimit }
            if String(decoding: menu, as: UTF8.self).contains("Opt>") {
                selected = true; menu = Data(); return asset.host + "\r"
            }
        }
        if selected, let announced = route.asset {
            guard announced == asset else { throw ResourceMonitorError.invalidTarget }
            capture = AITerminalCapture(maximumBytes: 4096)
            return capture!.commandLine(Self.identityCommand) + "\r"
        }
        return nil
    }
    public static let identityCommand = #"""
        stty -echo 2>/dev/null
        printf '%s\n' "$(hostname)" "$(id -un)" "$(hostname -I 2>/dev/null || ifconfig 2>/dev/null | awk '/inet /{printf "%s ",$2}')" "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.boottime)"
        """#
    public static func guardCommand(_ identity: [String]) -> String {
        "[ \"$(hostname)\" = " + ShellArgument.quote(identity[0]) + " ] && [ \"$(id -un)\" = " + ShellArgument.quote(identity[1])
            + " ] && [ \"$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.boottime)\" = " + ShellArgument.quote(identity[3]) + " ] || exit 76\n"
    }
}
