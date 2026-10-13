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
    private var reader: DispatchSourceTimer?
    private var deadline: DispatchWorkItem?
    private var data = Data()
    private var failure: ResourceMonitorError?
    private var completion: ((Result<Data, ResourceMonitorError>) -> Void)?
    private let maximumBytes: Int
    private var finished = false

    init(executable: String, arguments: [String], timeout: TimeInterval = 8,
         maximumBytes: Int = RemoteMetricsCommand.maximumBytes,
         completion: @escaping (Result<Data, ResourceMonitorError>) -> Void) {
        self.maximumBytes = maximumBytes; self.completion = completion
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        // Do not inherit askpass credentials/context, shell startup hooks or SSH_AUTH_SOCK.
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LC_ALL": "C",
                               "LANG": "C", "SHELL": "/bin/sh", "SSH_ASKPASS_REQUIRE": "never"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        // The handler keeps the job alive until the OS has reaped the child, even after
        // a tab closes. Clear it on completion to break that temporary ownership cycle.
        process.terminationHandler = { [self] _ in Task { @MainActor in self.didExit() } }
        do {
            let fd = output.fileHandleForReading.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw ResourceMonitorError.launchFailed }
            try process.run()
            try? output.fileHandleForWriting.close()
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
            process.terminationHandler = nil
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
            finished = true; self.completion = nil
            // Never call back synchronously from init before its caller has stored the job.
            Task { @MainActor in completion(.failure(.launchFailed)) }
        }
    }
    func cancel() { stop(.cancelled) }
    private func stop(_ error: ResourceMonitorError) {
        guard !finished, failure == nil else { return }
        failure = error
        if process.isRunning {
            process.terminate()
            // A stuck SSH child must not leak or hold a channel indefinitely. isRunning
            // belongs to this Process object, avoiding a delayed kill of a recycled PID.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                MainActor.assumeIsolated {
                    if !finished, process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }
    private func drain() {
        guard !finished else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let fd = output.fileHandleForReading.fileDescriptor
        // Even a noisy server cannot monopolise the UI thread or allocate unbounded RAM.
        for _ in 0..<16 {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                if failure != nil { continue }
                guard count <= maximumBytes - data.count else { stop(.outputLimit); continue }
                data.append(contentsOf: buffer.prefix(count))
            } else if count < 0, errno == EINTR { continue }
            else { return }
        }
    }
    private func didExit() {
        guard !finished else { return }
        drain(); finished = true
        deadline?.cancel(); deadline = nil
        reader?.cancel(); reader = nil
        try? output.fileHandleForReading.close()
        process.terminationHandler = nil
        let completion = self.completion; self.completion = nil
        if let failure { completion?(.failure(failure)) }
        else if process.terminationStatus != 0 { completion?(.failure(.commandFailed(process.terminationStatus))) }
        else { completion?(.success(data)) }
    }
}
