import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Bounded nonblocking pipe reader. All mutable state stays on MainActor; launching a
/// child never waits for it on the UI thread. This process is NOT the terminal SSH.
@MainActor
final class MonitorProcess {
    private let process = Process()
    private let output = Pipe()
    private let errors = Pipe()
    private var reader: DispatchSourceTimer?
    private var deadline: DispatchWorkItem?
    private var data = Data()
    private var errorData = Data()
    private var failure: ResourceMonitorError?
    private var completion: ((Result<Data, ResourceMonitorError>) -> Void)?
    private let maximumBytes: Int
    private let onOutput: ((Data) -> Void)?
    private var finished = false
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private var diagnostics = ["job": UUID().uuidString]
    private var diagnosticKey = "local"

    init(executable: String, arguments: [String], timeout: TimeInterval = 8,
         maximumBytes: Int = RemoteMetricsCommand.maximumBytes,
         onOutput: ((Data) -> Void)? = nil,
         completion: @escaping (Result<Data, ResourceMonitorError>) -> Void) {
        self.maximumBytes = maximumBytes; self.onOutput = onOutput; self.completion = completion
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        if let index = arguments.firstIndex(of: "-S"), arguments.indices.contains(index + 1) {
            let status = SSHControlSocket.inspect(arguments[index + 1])
            diagnostics.merge(status.fields) { _, new in new }
            diagnosticKey = arguments[index + 1]
        }
        diagnostics["timeout_seconds"] = String(timeout)
        diagnostics["maximum_sample_bytes"] = String(maximumBytes)
        RuntimeLog.shared.debug("monitor", "process_preparing", fields: diagnostics)
        // Do not inherit askpass credentials/context, shell startup hooks or SSH_AUTH_SOCK.
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LC_ALL": "C",
                               "LANG": "C", "SHELL": "/bin/sh", "SSH_ASKPASS_REQUIRE": "never"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output; process.standardError = errors
        // The handler keeps the job alive until the OS has reaped the child, even after
        // a tab closes. Clear it on completion to break that temporary ownership cycle.
        process.terminationHandler = { [self] _ in Task { @MainActor in self.didExit() } }
        do {
            for fd in [output.fileHandleForReading.fileDescriptor, errors.fileHandleForReading.fileDescriptor] {
                let flags = fcntl(fd, F_GETFL)
                guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw ResourceMonitorError.launchFailed }
            }
            try process.run()
            try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
            diagnostics["pid"] = String(process.processIdentifier)
            RuntimeLog.shared.record(.info, "monitor", "process_started", fields: diagnostics,
                                     throttleKey: "monitor.start." + diagnosticKey)
            // A short-lived nonblocking drain timer avoids file-descriptor reuse races
            // between Process/Foundation and a separately registered dispatch IO source.
            let source = DispatchSource.makeTimerSource(queue: .main)
            source.schedule(deadline: .now(), repeating: .milliseconds(20))
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.drain() } }
            reader = source; source.resume()
            let deadline = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.stop(.timeout) } }
            self.deadline = deadline
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout), execute: deadline)
        } catch {
            RuntimeLog.shared.record(.error, "monitor", "process_launch_failed",
                                     fields: diagnostics.merging(RuntimeLog.detailedErrorFields(error)) { _, new in new },
                                     throttleKey: "monitor.launch.failed." + diagnosticKey)
            process.terminationHandler = nil
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
            try? errors.fileHandleForReading.close(); try? errors.fileHandleForWriting.close()
            finished = true; self.completion = nil
            // Never call back synchronously from init before its caller has stored the job.
            Task { @MainActor in completion(.failure(.launchFailed)) }
        }
    }
    func cancel() { stop(.cancelled) }
    private func stop(_ error: ResourceMonitorError) {
        guard !finished, failure == nil else { return }
        failure = error
        RuntimeLog.shared.debug("monitor", "stop_requested", fields: diagnostics.merging([
            "reason": String(describing: error), "running": String(process.isRunning)]) { _, new in new })
        if process.isRunning {
            process.terminate()
            // A stuck SSH child must not leak or hold a channel indefinitely. isRunning
            // belongs to this Process object, avoiding a delayed kill of a recycled PID.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                MainActor.assumeIsolated {
                    if !finished, process.isRunning {
                        RuntimeLog.shared.debug("monitor", "force_stop", fields: diagnostics)
                        _ = kill(process.processIdentifier, SIGKILL)
                    }
                }
            }
        }
    }
    private func drain() {
        guard !finished else { return }
        let sampleBefore = data.count, errorsBefore = errorData.count
        defer {
            if data.count != sampleBefore || errorData.count != errorsBefore {
                RuntimeLog.shared.debug("monitor", "pipe_progress", fields: diagnostics.merging([
                    "sample_bytes": String(data.count), "diagnostic_bytes": String(errorData.count)]) { _, new in new })
            }
        }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let fd = output.fileHandleForReading.fileDescriptor
        // Even a noisy server cannot monopolise the UI thread or allocate unbounded RAM.
        for _ in 0..<16 {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                if failure != nil { continue }
                guard count <= maximumBytes - data.count else { stop(.outputLimit); continue }
                let chunk = Data(buffer.prefix(count))
                data.append(chunk); onOutput?(chunk)
            } else if count < 0, errno == EINTR { continue }
            else { break }
        }
        // Drain separately even after the sample limit is exceeded. Keep at most 8 KiB
        // for classification; a verbose stderr must not block SSH or contaminate metrics.
        for _ in 0..<16 {
            let count = read(errors.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                let kept = min(count, max(0, 8192 - errorData.count))
                errorData.append(contentsOf: buffer.prefix(kept))
            } else if count < 0, errno == EINTR { continue }
            else { break }
        }
    }
    private func didExit() {
        guard !finished else { return }
        drain(); finished = true
        deadline?.cancel(); deadline = nil
        reader?.cancel(); reader = nil
        try? output.fileHandleForReading.close(); try? errors.fileHandleForReading.close()
        process.terminationHandler = nil
        let completion = self.completion; self.completion = nil
        diagnostics["exit_code"] = String(process.terminationStatus)
        diagnostics["exit_reason"] = process.terminationReason == .exit ? "exit" : "signal"
        diagnostics["diagnostic_bytes"] = String(errorData.count)
        diagnostics["duration_ms"] = String(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
        diagnostics["sample_bytes"] = String(data.count)
        diagnostics["ssh_diagnostic"] = RuntimeLog.sshDiagnostic(errorData)
        let result: Result<Data, ResourceMonitorError>
        if let failure { result = .failure(failure) }
        else if process.terminationStatus != 0 { result = .failure(.commandFailed(process.terminationStatus)) }
        else { result = .success(data) }
        switch result {
        case .success:
            RuntimeLog.shared.record(.info, "monitor", "process_completed", fields: diagnostics,
                                     throttleKey: "monitor.complete." + diagnosticKey)
        case .failure(let error):
            diagnostics.merge(RuntimeLog.detailedErrorFields(error)) { _, new in new }
            RuntimeLog.shared.record(error == .cancelled ? .info : .error, "monitor", "process_failed",
                                     fields: diagnostics, throttleKey: "monitor.failed." + diagnosticKey + String(describing: error))
        }
        completion?(result)
    }
}
