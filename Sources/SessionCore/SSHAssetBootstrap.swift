import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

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
            guard result.exitCode == 0, !result.truncated, [4, 5].contains(fields.count),
                  fields[1] == asset.username, !fields[0].isEmpty, !fields[3].isEmpty,
                  [fields[0], fields[3]].allSatisfy({ !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
                throw ResourceMonitorError.unavailable("目标身份校验失败：未取得匹配的用户及完整主机身份，未采集或执行操作。")
            }
            let localAddresses = fields[2].split(whereSeparator: \.isWhitespace).compactMap { Self.addressKey(String($0)) }
            let selectedAddress = Self.addressKey(asset.host)
            let matchesLocal = fields[0] == asset.host || selectedAddress.map(localAddresses.contains) == true
            // An asset address can be a public/NAT endpoint or DNS alias. KoKo's
            // exact route event was checked before this nonce-framed receipt.
            // In that case require sshd's real server endpoint on a local NIC;
            // never infer identity from the terminal prompt or public egress IP.
            let serverAddress = fields.count == 5 ? Self.sshServerAddress(fields[4]) : nil
            guard matchesLocal || serverAddress.map(localAddresses.contains) == true else {
                throw ResourceMonitorError.unavailable("目标身份校验失败：资产地址未直接匹配，且缺少有效的 SSH 本机端点证据，未采集或执行操作。")
            }
            // Keep the existing host/user/boot identity used to pin every query
            // and container terminal. Transport evidence is session-specific.
            identity = Array(fields.prefix(4)); capture = nil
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
            return capture!.commandLine(Self.assetIdentityCommand) + "\r"
        }
        return nil
    }
    public static let identityCommand = #"""
        stty -echo 2>/dev/null
        printf '%s\n' "$(hostname)" "$(id -un)" "$(hostname -I 2>/dev/null || ifconfig 2>/dev/null | awk '/inet /{printf "%s ",$2}')" "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.boottime)"
        """#
    public static var assetIdentityCommand: String {
        identityCommand + "\nprintf '%s\\n' \"SSH_CONNECTION=${SSH_CONNECTION-}\""
    }
    private static func sshServerAddress(_ evidence: String) -> [UInt8]? {
        let prefix = "SSH_CONNECTION="
        guard evidence.hasPrefix(prefix) else { return nil }
        let fields = evidence.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace)
        guard fields.count == 4, addressKey(String(fields[0])) != nil else { return nil }
        for index in [1, 3] {
            let value = fields[index]
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = Int(value), (1...65535).contains(port) else { return nil }
        }
        return addressKey(String(fields[2]))
    }
    private static func addressKey(_ value: String) -> [UInt8]? {
        guard !value.isEmpty, value.utf8.count <= 128,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let parts = value.split(separator: "%", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        if parts.count == 2 {
            guard parts[0].contains(":"), !parts[1].isEmpty,
                  parts[1].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }) else { return nil }
        }
        let address = String(parts[0])
        var ipv4 = in_addr(), ipv6 = in6_addr()
        let mappedPrefix: [UInt8] = Array(repeating: 0, count: 10) + [255, 255]
        if address.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            let bytes = withUnsafeBytes(of: &ipv4.s_addr) { Array($0) }
            guard bytes.contains(where: { $0 != 0 }) else { return nil }
            return mappedPrefix + bytes
        }
        guard address.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        guard bytes.contains(where: { $0 != 0 }), !(bytes.starts(with: mappedPrefix) && bytes.suffix(4).allSatisfy({ $0 == 0 })) else { return nil }
        return bytes
    }
    public static func guardCommand(_ identity: [String]) -> String {
        "[ \"$(hostname)\" = " + ShellArgument.quote(identity[0]) + " ] && [ \"$(id -un)\" = " + ShellArgument.quote(identity[1])
            + " ] && [ \"$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.boottime)\" = " + ShellArgument.quote(identity[3]) + " ] || exit 76\n"
    }
}
