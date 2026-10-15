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
        case "ready": L10n.text("ssh_control_socket.the_local_ssh_multiplexing_socket_is_ready")
        case "invalid_path": L10n.text("ssh_control_socket.the_local_ssh_multiplexing_path_is_invalid_or_too")
        case "directory_missing": L10n.text("ssh_control_socket.the_local_ssh_multiplexing_directory_does_not_exist")
        case "socket_missing": L10n.text("ssh_control_socket.the_terminal_is_logged_in_but_the_primary_ssh")
        case "unsafe_directory", "unsafe_socket": L10n.text("ssh_control_socket.the_local_ssh_multiplexing_directory_or_socket_has_an")
        default: L10n.text("ssh_control_socket.unable_to_read_the_local_ssh_multiplexing_directory_or")
        }
    }
}
public struct SSHControlSocketError: Error, LocalizedError, Sendable {
    public let status: SSHControlSocketStatus
    public var errorDescription: String? {
        L10n.text("ssh_control_socket.dl_mux_reconnect_this_tab_and_try_again_if", "\(status.explanation)", "\(status.code)")
    }
}
public enum SSHControlSocket {
    public static func inspect(_ path: String) -> SSHControlSocketStatus {
        let validation = SSHControlPath.validation(path)
        var fields = validation.fields
        func result(_ code: String) -> SSHControlSocketStatus {
            var values = fields; values["socket_state"] = code
            return SSHControlSocketStatus(code: code, fields: values)
        }
        guard validation.isValid else { return result("invalid_path") }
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
