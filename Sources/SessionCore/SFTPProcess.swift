import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

protocol SFTPTransport: AnyObject {
    func send(_ payload: Data) throws
    func receive() throws -> Data
    func close()
    var operationTimeout: TimeInterval { get }
    func pipeline(nextRequest: () throws -> Data?, onResponse: (Data) throws -> Void,
                  isComplete: () -> Bool) throws
}

extension SFTPTransport {
    var operationTimeout: TimeInterval { 20 }
    func pipeline(nextRequest: () throws -> Data?, onResponse: (Data) throws -> Void,
                  isComplete: () -> Bool) throws {
        while !isComplete() {
            while let request = try nextRequest() { try send(request) }
            if !isComplete() { try onResponse(receive()) }
        }
    }
}

func sftpCloseDescriptor(_ fd: Int32) {
    guard fd >= 0 else { return }
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #else
    _ = Glibc.close(fd)
    #endif
}

/// Blocking operations run on a worker, never AppKit's main actor. Nonblocking descriptors,
/// bounded framing, stderr draining and monotonic per-message deadlines avoid pipe deadlocks.
final class SFTPProcessTransport: SFTPTransport {
    private let process = Process()
    private let output = Pipe()
    private let errors = Pipe()
    private let cancellation: SFTPCancellation
    private let exitSignal = DispatchSemaphore(value: 0)
    private let timeout: TimeInterval
    private var inputFD: Int32 = -1
    private var errorEOF = false
    private var errorBytes = Data()
    private var closed = false
    private var reportedFailure = false
    private var diagnostics = ["job": UUID().uuidString]
    private let startedAt = ProcessInfo.processInfo.systemUptime

    convenience init(endpoint: SFTPEndpoint, cancellation: SFTPCancellation) throws {
        try cancellation.check()
        try SSHControlSocket.requireReady(endpoint.socketPath, category: "sftp")
        try self.init(executable: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: endpoint.arguments,
                      cancellation: cancellation,
                      diagnosticFields: ["generation": endpoint.generation.uuidString, "socket_path": endpoint.socketPath])
    }
    // Internal injection for deterministic pipe/timeout tests; the application always uses /usr/bin/ssh.
    init(executable: URL, arguments: [String], cancellation: SFTPCancellation, timeout: TimeInterval = 20,
         diagnosticFields: [String: String] = [:]) throws {
        self.cancellation = cancellation; self.timeout = max(0.1, min(timeout, 60))
        diagnostics.merge(diagnosticFields) { _, new in new }
        diagnostics["timeout_seconds"] = String(self.timeout)
        RuntimeLog.shared.debug("sftp", "process_preparing", fields: diagnostics)
        try cancellation.check()
        var sockets: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let socketType = SOCK_STREAM
        #else
        let socketType = Int32(SOCK_STREAM.rawValue)
        #endif
        guard socketpair(AF_UNIX, socketType, 0, &sockets) == 0 else { throw SFTPError.local(L10n.text("sftp_process.unable_to_create_transfer_channel")) }
        inputFD = sockets[0]
        let childInput = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        defer { try? childInput.close() }
        for fd in sockets { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        #if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(inputFD, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            sftpCloseDescriptor(inputFD); inputFD = -1; throw SFTPError.local(L10n.text("sftp_process.unable_to_secure_transfer_channel"))
        }
        #endif
        process.executableURL = executable; process.arguments = arguments
        process.terminationHandler = { [exitSignal] _ in exitSignal.signal() }
        var environment = ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where key.hasPrefix("DOCKLARK_") || key.hasPrefix("SSH_ASKPASS") { environment.removeValue(forKey: key) }
        environment["LC_ALL"] = "C"
        process.environment = environment
        process.standardInput = childInput; process.standardOutput = output; process.standardError = errors
        do {
            try process.run()
            diagnostics["pid"] = String(process.processIdentifier)
            RuntimeLog.shared.record(.info, "sftp", "process_started", fields: diagnostics)
            try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
            for fd in [inputFD, output.fileHandleForReading.fileDescriptor, errors.fileHandleForReading.fileDescriptor] {
                let flags = fcntl(fd, F_GETFL)
                guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw SFTPError.local(L10n.text("sftp_process.unable_to_configure_transfer_channel")) }
            }
        } catch {
            recordFailure(error, stage: "launch")
            close(); throw SFTPError.unavailable(SFTPPath.display(error.localizedDescription))
        }
    }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var operationTimeout: TimeInterval { timeout }
    private func check(_ deadline: TimeInterval) throws {
        try cancellation.check()
        guard !closed else { throw SFTPError.cancelled }
        guard now < deadline else { throw SFTPError.timeout }
    }
    private func failure() -> SFTPError {
        let text = SFTPPath.display(String(decoding: errorBytes, as: UTF8.self))
        return .unavailable(text.isEmpty ? L10n.text("sftp_process.the_server_closed_the_dedicated_file_transfer_channel_check") : text)
    }
    private func drainErrors() {
        guard !errorEOF else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        for _ in 0..<8 {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                #if canImport(Darwin)
                Darwin.read(errors.fileHandleForReading.fileDescriptor, raw.baseAddress!, raw.count)
                #else
                Glibc.read(errors.fileHandleForReading.fileDescriptor, raw.baseAddress!, raw.count)
                #endif
            }
            if count <= 0 { if count == 0 { errorEOF = true }; return }
            let kept = min(count, max(0, 8192 - errorBytes.count))
            if kept > 0 { errorBytes.append(contentsOf: buffer.prefix(kept)) }
        }
    }
    private func wait(_ fd: Int32, event: Int16, deadline: TimeInterval) throws {
        while true {
            try check(deadline)
            var descriptors = [pollfd(fd: fd, events: event, revents: 0),
                               pollfd(fd: errorEOF ? -1 : errors.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)]
            let result = descriptors.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), 100) }
            if result < 0 { if errno == EINTR { continue }; throw failure() }
            if descriptors[1].revents != 0 { drainErrors() }
            if descriptors[0].revents & Int16(POLLNVAL) != 0 { throw failure() }
            if descriptors[0].revents & (event | Int16(POLLHUP) | Int16(POLLERR)) != 0 { return }
        }
    }
    func send(_ payload: Data) throws {
        diagnostics["request_type"] = String(payload.first ?? 0)
        RuntimeLog.shared.debug("sftp", "request_sending", fields: diagnostics.merging(SFTPWireDiagnostics.fields(payload)) { _, new in new })
        do {
            try sendFrame(payload)
            RuntimeLog.shared.debug("sftp", "request_sent", fields: diagnostics.merging(SFTPWireDiagnostics.fields(payload)) { _, new in new })
        }
        catch { recordFailure(error, stage: "send"); throw error }
    }
    private func sendFrame(_ payload: Data) throws {
        let framed = try SFTPWire.frame(payload), deadline = now + timeout
        var offset = 0
        while offset < framed.count {
            try wait(inputFD, event: Int16(POLLOUT), deadline: deadline)
            let count = framed.withUnsafeBytes { raw -> Int in
                #if canImport(Darwin)
                Darwin.send(inputFD, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                #else
                Glibc.send(inputFD, raw.baseAddress!.advanced(by: offset), raw.count - offset, Int32(MSG_NOSIGNAL))
                #endif
            }
            if count < 0 { if errno == EINTR || errno == EAGAIN { continue }; drainErrors(); throw failure() }
            guard count > 0 else { throw failure() }; offset += count
        }
    }
    private func read(_ count: Int, deadline: TimeInterval) throws -> Data {
        // Darwin's FileHandle.fileDescriptor raises an Objective-C exception after close().
        // Reject closed/cancelled reads before touching the handle; wait() is too late.
        try check(deadline)
        var result = Data(), buffer = [UInt8](repeating: 0, count: min(count, 16_384))
        let fd = output.fileHandleForReading.fileDescriptor
        while result.count < count {
            try wait(fd, event: Int16(POLLIN), deadline: deadline)
            let remaining = count - result.count
            let received = buffer.withUnsafeMutableBytes { raw -> Int in
                #if canImport(Darwin)
                Darwin.read(fd, raw.baseAddress!, min(raw.count, remaining))
                #else
                Glibc.read(fd, raw.baseAddress!, min(raw.count, remaining))
                #endif
            }
            if received < 0 { if errno == EINTR || errno == EAGAIN { continue }; throw failure() }
            guard received > 0 else { drainErrors(); throw failure() }
            result.append(contentsOf: buffer.prefix(received))
        }
        return result
    }
    func receive() throws -> Data {
        let started = now
        RuntimeLog.shared.debug("sftp", "response_waiting", fields: diagnostics)
        do {
            let packet = try receiveFrame()
            var fields = diagnostics
            fields["wait_ms"] = String(Int((now - started) * 1000))
            RuntimeLog.shared.debug("sftp", "response_received", fields: fields.merging(SFTPWireDiagnostics.fields(packet)) { _, new in new })
            return packet
        }
        catch { recordFailure(error, stage: "receive"); throw error }
    }
    private func receiveFrame() throws -> Data {
        let deadline = now + timeout
        var header = SFTPReader(try read(4, deadline: deadline))
        let count = Int(try header.uint32())
        guard count > 0, count <= SFTPWire.maximumPacket else { throw SFTPError.invalidPacket }
        return try read(count, deadline: deadline)
    }
    /// Pump both pipes on the same owner thread. Sending an entire write window before
    /// draining replies can deadlock when ssh's stdout and stdin both fill up.
    func pipeline(nextRequest: () throws -> Data?, onResponse: (Data) throws -> Void,
                  isComplete: () -> Bool) throws {
        var outgoing: Data?, sent = 0, incoming = Data()
        var sendDeadline = now + timeout, receiveDeadline = now + timeout
        var buffer = [UInt8](repeating: 0, count: 65_536)
        do {
            try check(receiveDeadline)
            let outputFD = output.fileHandleForReading.fileDescriptor
            while !isComplete() {
                try check(receiveDeadline)
                if outgoing == nil, let payload = try nextRequest() {
                    outgoing = try SFTPWire.frame(payload); sent = 0; sendDeadline = now + timeout
                    RuntimeLog.shared.debug("sftp", "pipeline_request", fields: diagnostics.merging(SFTPWireDiagnostics.fields(payload)) { _, new in new })
                }
                if outgoing != nil { try check(sendDeadline) }
                var descriptors = [pollfd(fd: inputFD, events: outgoing == nil ? 0 : Int16(POLLOUT), revents: 0),
                                   pollfd(fd: outputFD, events: Int16(POLLIN), revents: 0),
                                   pollfd(fd: errorEOF ? -1 : errors.fileHandleForReading.fileDescriptor,
                                          events: Int16(POLLIN), revents: 0)]
                let ready = descriptors.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), 100) }
                if ready < 0 { if errno == EINTR { continue }; throw failure() }
                if descriptors[2].revents != 0 { drainErrors() }
                guard descriptors.allSatisfy({ $0.revents & Int16(POLLNVAL) == 0 }) else { throw failure() }
                // Drain replies before feeding more bytes into ssh.
                if descriptors[1].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                    let count = buffer.withUnsafeMutableBytes { raw -> Int in
                        #if canImport(Darwin)
                        Darwin.read(outputFD, raw.baseAddress!, raw.count)
                        #else
                        Glibc.read(outputFD, raw.baseAddress!, raw.count)
                        #endif
                    }
                    if count < 0 { if errno != EINTR && errno != EAGAIN { throw failure() } }
                    else {
                        guard count > 0 else { drainErrors(); throw failure() }
                        incoming.append(contentsOf: buffer.prefix(count))
                        var consumed = 0
                        while incoming.count - consumed >= 4 {
                            let start = incoming.startIndex + consumed
                            let length = incoming[start..<(start + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                            guard length > 0, length <= SFTPWire.maximumPacket else { throw SFTPError.invalidPacket }
                            guard incoming.count - consumed >= Int(length) + 4 else { break }
                            let packet = incoming.subdata(in: (start + 4)..<(start + 4 + Int(length)))
                            consumed += Int(length) + 4
                            try onResponse(packet); receiveDeadline = now + timeout
                            RuntimeLog.shared.debug("sftp", "pipeline_response", fields: diagnostics.merging(SFTPWireDiagnostics.fields(packet)) { _, new in new })
                        }
                        if consumed > 0 { incoming.removeFirst(consumed) }
                        guard incoming.count <= SFTPWire.maximumPacket + 4 else { throw SFTPError.limit }
                    }
                }
                if let frame = outgoing, descriptors[0].revents & Int16(POLLOUT | POLLHUP | POLLERR) != 0 {
                    let count = frame.withUnsafeBytes { raw -> Int in
                        #if canImport(Darwin)
                        Darwin.send(inputFD, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                        #else
                        Glibc.send(inputFD, raw.baseAddress!.advanced(by: sent), raw.count - sent, Int32(MSG_NOSIGNAL))
                        #endif
                    }
                    if count < 0 { if errno != EINTR && errno != EAGAIN { drainErrors(); throw failure() } }
                    else {
                        guard count > 0 else { throw failure() }; sent += count
                        if sent == frame.count { outgoing = nil }
                    }
                }
            }
            guard outgoing == nil, incoming.isEmpty else { throw SFTPError.invalidPacket }
        } catch { recordFailure(error, stage: "pipeline"); throw error }
    }
    private func recordFailure(_ error: Error, stage: String) {
        guard !reportedFailure || RuntimeLog.shared.isDebugEnabled else { return }; reportedFailure = true
        var fields = diagnostics.merging(RuntimeLog.detailedErrorFields(error)) { _, new in new }
        fields["stage"] = stage
        fields["cancelled"] = String(cancellation.isCancelled)
        fields["closed"] = String(closed)
        fields["diagnostic_bytes"] = String(errorBytes.count)
        fields["ssh_diagnostic"] = RuntimeLog.sshDiagnostic(errorBytes)
        fields["duration_ms"] = String(Int((now - startedAt) * 1000))
        if diagnostics["pid"] != nil, !process.isRunning { fields["exit_code"] = String(process.terminationStatus) }
        RuntimeLog.shared.record((error as? SFTPError) == .cancelled ? .info : .error,
                                 "sftp", "process_failed", fields: fields)
    }
    func close() {
        guard !closed else { return }; closed = true
        RuntimeLog.shared.record(.info, "sftp", "process_closed", fields: diagnostics)
        sftpCloseDescriptor(inputFD); inputFD = -1
        try? output.fileHandleForReading.close(); try? errors.fileHandleForReading.close()
        try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            _ = exitSignal.wait(timeout: .now() + 0.3)
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = exitSignal.wait(timeout: .now() + 0.3)
            }
        }
        if diagnostics["pid"] != nil {
            // waitUntilExit can strand a background run loop when several mux clients
            // exit together. Foundation owns reaping; the handler above supplies a
            // bounded wait without running a second task run loop on the worker.
            var fields = diagnostics
            fields["duration_ms"] = String(Int((now - startedAt) * 1000))
            if !process.isRunning { fields["exit_code"] = String(process.terminationStatus) }
            RuntimeLog.shared.debug("sftp", process.isRunning ? "process_exit_pending" : "process_reaped", fields: fields)
        }
    }
    deinit { close() }
}
