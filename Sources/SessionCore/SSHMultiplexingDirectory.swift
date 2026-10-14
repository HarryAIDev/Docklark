import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum SSHMultiplexingDirectoryError: Error, LocalizedError, Equatable, Sendable {
    case invalidPath
    case cannotCreate(Int32)
    case cannotInspect(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidPath:
            "SSH 本地短复用路径校验失败 [DL-MUX-PATH]；请重新连接当前标签。仍失败时通过“帮助 → 导出诊断日志”提供记录。"
        case .cannotCreate(let code):
            "无法创建 SSH 本地复用目录 [DL-MUX-MKDIR，系统错误码 \(code)]；请重新连接当前标签，或通过“帮助 → 导出诊断日志”提供记录。终端登录不受影响。"
        case .cannotInspect(let code):
            "无法校验 SSH 本地复用目录 [DL-MUX-STAT，系统错误码 \(code)]；未启用辅助通道，请重新连接当前标签并导出诊断日志。"
        }
    }
}

/// Owns only the local rendezvous address for ONE SSH connection generation.
/// Creating it performs no network I/O and opens neither SFTP nor remote exec.
/// Keep it alive until the master process exits; never share it with SessionBridge,
/// another tab, or a reconnect. Callers serialize access (SSHSession uses MainActor).
public final class SSHMultiplexingDirectory {
    public let generation: UUID
    public let directoryPath: String
    public let socketPath: String
    private let device: dev_t
    private let inode: ino_t
    private var closed = false

    public init(generation: UUID) throws {
        self.generation = generation
        // One full UUID in the parent is enough to distinguish generations. The old
        // bridge-parent + second UUID filename consumed the Unix socket path budget.
        directoryPath = SSHControlPath.sessionDirectoryPath(id: generation)
        socketPath = directoryPath + "/m"
        let fields = ["generation": generation.uuidString, "socket_path": socketPath,
                      "path_bytes": String(socketPath.utf8.count),
                      "path_limit": String(SSHControlPath.maximumPathBytes), "alias_reserve_bytes": "8"]
        guard SSHControlPath.isSafeForMultiplexing(socketPath),
              socketPath.utf8.count + "/private".utf8.count <= SSHControlPath.maximumPathBytes else {
            RuntimeLog.shared.record(.error, "ssh", "control_path_invalid", fields: fields)
            throw SSHMultiplexingDirectoryError.invalidPath
        }
        // mkdir is exclusive: never adopt/chmod an existing directory or follow a link.
        guard mkdir(directoryPath, 0o700) == 0 else {
            let code = errno
            RuntimeLog.shared.record(.error, "ssh", "control_directory_create_failed",
                                     fields: fields.merging(["errno": String(code)]) { _, new in new })
            throw SSHMultiplexingDirectoryError.cannotCreate(code)
        }
        var info = stat()
        guard lstat(directoryPath, &info) == 0 else {
            let code = errno
            _ = rmdir(directoryPath)
            RuntimeLog.shared.record(.error, "ssh", "control_directory_inspect_failed",
                                     fields: fields.merging(["errno": String(code)]) { _, new in new })
            throw SSHMultiplexingDirectoryError.cannotInspect(code)
        }
        device = info.st_dev; inode = info.st_ino
        RuntimeLog.shared.record(.info, "ssh", "control_directory_created",
                                 fields: fields.merging(["mode": String(info.st_mode & 0o777, radix: 8)]) { _, new in new })
    }

    public func close() {
        guard !closed else { return }
        closed = true
        var info = stat()
        guard lstat(directoryPath, &info) == 0,
              info.st_dev == device, info.st_ino == inode,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR), info.st_uid == geteuid() else {
            RuntimeLog.shared.record(.warning, "ssh", "control_directory_cleanup_skipped",
                                     fields: ["generation": generation.uuidString]); return
        }
        // Only remove our socket and empty directory, not arbitrary files recursively.
        // unlink does not follow a substituted socket symlink; rmdir rejects symlinks.
        _ = unlink(socketPath)
        let result = rmdir(directoryPath), code = errno
        RuntimeLog.shared.record(result == 0 ? .info : .warning, "ssh", "control_directory_closed",
                                 fields: ["generation": generation.uuidString, "errno": String(result == 0 ? 0 : code)])
    }

    deinit { close() }
}
