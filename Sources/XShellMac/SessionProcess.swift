import Foundation
import Darwin
import SwiftTerm
import CSafeFiles

/// LocalProcess's byte callback has no source argument. Give each PTY its own
/// delegate so drained output from an old process cannot enter a new transport.
@MainActor
final class SessionProcess: LocalProcessDelegate {
    let id = UUID()
    private(set) var child: LocalProcess!
    var onData: ((UUID, ArraySlice<UInt8>) -> Void)?
    var onExit: ((UUID, Int32?, String?) -> Void)?
    var windowSize: () -> winsize
    init(windowSize: @escaping () -> winsize) {
        self.windowSize = windowSize
        child = LocalProcess(delegate: self, dispatchQueue: .main, directDelivery: false)
    }
    func stop() {
        guard child.running else { return }
        xs_signal_terminal_session(child.shellPid, SIGHUP)
        child.terminate()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, self.child.running else { return }
            xs_signal_terminal_session(self.child.shellPid, SIGKILL)
        }
    }
    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { onData?(id, slice) }
    }
    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated { onExit?(id, exitCode, nil) }
    }
    nonisolated func processFailedToStart(_ source: LocalProcess, error: LocalProcessError) {
        MainActor.assumeIsolated { onExit?(id, nil, "启动失败：\(error)") }
    }
    nonisolated func getWindowSize() -> winsize { MainActor.assumeIsolated { windowSize() } }
}
