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
            "无法生成 SSH 本地短复用路径；请更新应用后重新连接当前标签。"
        case .cannotCreate(let code):
            "无法创建 SSH 本地复用目录（系统错误码 \(code)）；请检查 /tmp 权限并重新连接当前标签。终端登录不受影响。"
        case .cannotInspect(let code):
            "无法校验 SSH 本地复用目录（系统错误码 \(code)）；未启用辅助通道，请重新连接当前标签。"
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
        guard SSHControlPath.isSafeForMultiplexing(socketPath),
              socketPath.utf8.count + "/private".utf8.count <= SSHControlPath.maximumPathBytes else {
            throw SSHMultiplexingDirectoryError.invalidPath
        }
        // mkdir is exclusive: never adopt/chmod an existing directory or follow a link.
        guard mkdir(directoryPath, 0o700) == 0 else {
            throw SSHMultiplexingDirectoryError.cannotCreate(errno)
        }
        var info = stat()
        guard lstat(directoryPath, &info) == 0 else {
            let code = errno
            _ = rmdir(directoryPath)
            throw SSHMultiplexingDirectoryError.cannotInspect(code)
        }
        device = info.st_dev; inode = info.st_ino
    }

    public func close() {
        guard !closed else { return }
        closed = true
        var info = stat()
        guard lstat(directoryPath, &info) == 0,
              info.st_dev == device, info.st_ino == inode,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR), info.st_uid == geteuid() else { return }
        // Only remove our socket and empty directory, not arbitrary files recursively.
        // unlink does not follow a substituted socket symlink; rmdir rejects symlinks.
        _ = unlink(socketPath)
        _ = rmdir(directoryPath)
    }

    deinit { close() }
}
