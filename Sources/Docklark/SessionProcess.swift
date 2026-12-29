import Foundation
import Darwin
import SwiftTerm
import CSafeFiles
import SessionCore

/// LocalProcess's byte callback has no source argument. Give each PTY its own
/// delegate so drained output from an old process cannot enter a new transport.
@MainActor
final class SessionProcess: LocalProcessDelegate {
    let id = UUID()
    private(set) var child: LocalProcess!
    var onData: ((UUID, ArraySlice<UInt8>) -> Void)?
    var onExit: ((UUID, Int32?, String?) -> Void)?
    var windowSize: () -> winsize
    private var sawSSHRawMode = false

    /// OpenSSH restores its local PTY when the primary session closes, even
    /// while the master is still servicing multiplexed clients.
    func sshTerminalWasRestored() -> Bool {
        var settings = termios()
        let fd = child.childfd
        guard fd >= 0, tcgetattr(fd, &settings) == 0 else { return false }
        let flags = tcflag_t(ICANON | ECHO | ISIG)
        if settings.c_lflag & flags == 0 { sawSSHRawMode = true }
        return sawSSHRawMode && settings.c_lflag & flags == flags
    }

    init(windowSize: @escaping () -> winsize) {
        self.windowSize = windowSize
        child = LocalProcess(delegate: self, dispatchQueue: .main, directDelivery: false)
        RuntimeLog.shared.record(.info, "pty", "created", fields: ["process": id.uuidString])
    }
    func stop() {
        guard child.running else { return }
        RuntimeLog.shared.record(.info, "pty", "stop_requested", fields: ["process": id.uuidString, "pid": String(child.shellPid)])
        xs_signal_terminal_session(child.shellPid, SIGHUP)
        child.terminate()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, self.child.running else { return }
            RuntimeLog.shared.record(.warning, "pty", "force_stop", fields: ["process": self.id.uuidString])
            xs_signal_terminal_session(self.child.shellPid, SIGKILL)
        }
    }
    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { onData?(id, slice) }
    }
    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated {
            RuntimeLog.shared.record(exitCode == 0 ? .info : .warning, "pty", "exited",
                fields: ["process": id.uuidString, "exit_code": exitCode.map(String.init) ?? "unknown"])
            onExit?(id, exitCode, nil)
        }
    }
    nonisolated func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        MainActor.assumeIsolated {
            RuntimeLog.shared.record(.error, "pty", "launch_failed",
                fields: ["process": id.uuidString, "error_type": String(reflecting: type(of: error))])
            onExit?(id, nil, L10n.text("session_process.unable_to_start_process", "\(error)"))
        }
    }
    nonisolated func getWindowSize() -> winsize { MainActor.assumeIsolated { windowSize() } }
}
