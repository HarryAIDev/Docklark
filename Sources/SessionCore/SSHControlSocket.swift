import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A local-only preflight. It neither connects to a host nor authenticates a second time.
public struct SSHControlSocketStatus: Sendable {
    public let code: String
    public let fields: [String: String]
    public var isReady: Bool { code == "ready" }
    public var explanation: String {
        switch code {
        case "ready": "SSH 本地复用套接字已就绪。"
        case "invalid_path": "SSH 本地复用路径无效或过长。"
        case "directory_missing": "SSH 本地复用目录不存在。"
        case "socket_missing": "终端已登录，但主 SSH 未建立本地复用套接字。"
        case "unsafe_directory", "unsafe_socket": "SSH 本地复用目录或套接字的类型、归属或权限不安全。"
        default: "无法读取 SSH 本地复用目录或套接字。"
        }
    }
}
public struct SSHControlSocketError: Error, LocalizedError, Sendable {
    public let status: SSHControlSocketStatus
    public var errorDescription: String? {
        "\(status.explanation) [DL-MUX-\(status.code)] 请重新连接当前标签后重试；仍失败时通过“帮助 → 导出诊断日志”导出记录。"
    }
}
public enum SSHControlSocket {
    public static func inspect(_ path: String) -> SSHControlSocketStatus {
        var fields = ["path_bytes": String(path.utf8.count), "path_limit": String(SSHControlPath.maximumPathBytes)]
        func result(_ code: String) -> SSHControlSocketStatus {
            var values = fields; values["socket_state"] = code
            return SSHControlSocketStatus(code: code, fields: values)
        }
        guard SSHControlPath.isSafeForMultiplexing(path) else { return result("invalid_path") }
        fields["socket_path"] = path
        let parent = String(path[..<path.lastIndex(of: "/")!])
        var info = stat()
        guard lstat(parent, &info) == 0 else {
            let code = errno; fields["errno"] = String(code)
            return result(code == ENOENT ? "directory_missing" : "inspect_failed")
        }
        fields["directory_mode"] = String(info.st_mode & 0o777, radix: 8)
        fields["directory_owner_matches"] = String(info.st_uid == geteuid())
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR), info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o700 else { return result("unsafe_directory") }
        guard lstat(path, &info) == 0 else {
            let code = errno; fields["errno"] = String(code)
            return result(code == ENOENT ? "socket_missing" : "inspect_failed")
        }
        fields["socket_mode"] = String(info.st_mode & 0o777, radix: 8)
        fields["socket_owner_matches"] = String(info.st_uid == geteuid())
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK), info.st_uid == geteuid() else {
            return result("unsafe_socket")
        }
        return result("ready")
    }
    public static func requireReady(_ path: String, category: String) throws {
        let status = inspect(path)
        RuntimeLog.shared.record(status.isReady ? .info : .error, category, "control_socket_preflight",
                                 fields: status.fields, throttleKey: category + path + status.code)
        guard status.isReady else { throw SSHControlSocketError(status: status) }
    }
}
