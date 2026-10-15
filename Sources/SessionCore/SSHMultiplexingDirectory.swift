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
            L10n.text("ssh_multiplexing_directory.local_ssh_multiplexing_path_validation_failed_dl_mux_path")
        case .cannotCreate(let code):
            L10n.text("ssh_multiplexing_directory.unable_to_create_the_local_ssh_multiplexing_directory_dl", "\(code)")
        case .cannotInspect(let code):
            L10n.text("ssh_multiplexing_directory.unable_to_validate_the_local_ssh_multiplexing_directory_dl", "\(code)")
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
        let validation = SSHControlPath.validation(socketPath)
        let fields = validation.fields.merging(["generation": generation.uuidString, "socket_path": socketPath]) { _, new in new }
        RuntimeLog.shared.debug("ssh", "control_path_validated", fields: fields)
        guard validation.isValid, validation.aliasFits else {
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
