#if os(macOS)
import Foundation
import Darwin
import CryptoKit
import XCTest
@testable import SessionCore

private final class LoopbackSFTPServer {
    let root = SSHControlPath.sessionDirectory()
    let server = Process(), master = Process()
    private var closed = false
    let endpoint: SFTPEndpoint
    init(maxSessions: Int = 10) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SFTPError.local("test socket") }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        Darwin.close(fd)
        guard bound == 0 else { throw SFTPError.local("test bind") }
        let port = Int(UInt16(bigEndian: address.sin_port)), socketPath = root.path + "/m"
        endpoint = try SFTPEndpoint(generation: UUID(), socketPath: socketPath, host: "127.0.0.1", port: port, username: NSUserName())
        do {
            for name in ["host", "identity"] {
                let command = Process(); command.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
                command.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", root.appendingPathComponent(name).path]
                command.standardOutput = FileHandle.nullDevice; command.standardError = FileHandle.nullDevice
                try command.run(); command.waitUntilExit()
                guard command.terminationStatus == 0 else { throw SFTPError.local("test key generation") }
            }
            let config = """
            Port \(port)
            ListenAddress 127.0.0.1
            HostKey \(root.path)/host
            PidFile \(root.path)/sshd.pid
            AuthorizedKeysFile \(root.path)/identity.pub
            StrictModes no
            UsePAM no
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            MaxSessions \(maxSessions)
            Subsystem sftp internal-sftp
            LogLevel ERROR
            """
            let configURL = root.appendingPathComponent("sshd_config")
            try config.write(to: configURL, atomically: true, encoding: .utf8)
            server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd"); server.arguments = ["-D", "-e", "-f", configURL.path]
            server.standardOutput = FileHandle.nullDevice; server.standardError = FileHandle.nullDevice; try server.run()
            master.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            master.arguments = ["-F", "/dev/null", "-M", "-N", "-S", socketPath, "-o", "ControlPersist=no", "-o", "Compression=no",
                "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=\(root.path)/known_hosts",
                "-o", "IdentitiesOnly=yes", "-i", root.appendingPathComponent("identity").path, "-p", String(port), "\(NSUserName())@127.0.0.1"]
            master.standardOutput = FileHandle.nullDevice; master.standardError = FileHandle.nullDevice
            Thread.sleep(forTimeInterval: 0.1); try master.run()
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline && master.isRunning && !SSHControlSocket.inspect(socketPath).isReady { Thread.sleep(forTimeInterval: 0.02) }
            guard SSHControlSocket.inspect(socketPath).isReady else { throw SFTPError.local("loopback master unavailable") }
        } catch { close(); throw error }
    }
    func close() {
        guard !closed else { return }; closed = true
        for process in [master, server] where process.isRunning { process.terminate(); process.waitUntilExit() }
        try? FileManager.default.removeItem(at: root)
    }
    deinit { close() }
}
private final class LoopbackResults: @unchecked Sendable {
    let lock = NSLock()
    var remaining: Int
    var error: SFTPError?
    var limited = false
    init(_ count: Int) { remaining = count }
}

final class SFTPLoopbackTests: XCTestCase {
    private func run(_ requests: [SFTPTransferRequest], endpoint: SFTPEndpoint, concurrency: Int) throws -> Bool {
        let state = LoopbackResults(requests.count), done = DispatchSemaphore(value: 0)
        let scheduler = SFTPTransferScheduler(endpoint: endpoint, maxConcurrentFiles: concurrency) { event in
            state.lock.withLock {
                switch event {
                case .finished(_, let result):
                    if case .failure(let error) = result, state.error == nil { state.error = error }
                    state.remaining -= 1; if state.remaining == 0 { done.signal() }
                case .activity(let activity): if activity.limit < activity.requestedLimit { state.limited = true }
                default: break
                }
            }
        }
        defer { scheduler.shutdown() }
        for request in requests { scheduler.enqueue(id: UUID(), request: request, cancellation: SFTPCancellation()) }
        guard done.wait(timeout: .now() + 15) == .success else {
            print("SFTP_TIMEOUT \(scheduler.diagnosticFields())")
            throw SFTPError.timeout
        }
        return try state.lock.withLock { if let error = state.error { throw error }; return state.limited }
    }
    func testRealSFTPFolderRoundTripAndServerChannelLimit() throws {
        let server = try LoopbackSFTPServer(maxSessions: 2); defer { server.close() }
        let source = server.root.appendingPathComponent("source/目录"), remote = server.root.appendingPathComponent("remote"), output = server.root.appendingPathComponent("output")
        for url in [source.appendingPathComponent("空"), remote, output] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let bytes = Data((0..<400_017).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        for index in 0..<6 { try bytes.write(to: source.appendingPathComponent(index == 0 ? ".隐藏" : "file\(index)")) }
        let limited = try run([.upload(source, remote.path), .download(remote.appendingPathComponent("目录").path, output)], endpoint: server.endpoint, concurrency: 5)
        XCTAssertTrue(limited)
        for index in 0..<6 {
            let actual = try Data(contentsOf: output.appendingPathComponent("目录/" + (index == 0 ? ".隐藏" : "file\(index)")))
            XCTAssertEqual(SHA256.hash(data: actual), SHA256.hash(data: bytes))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("目录/空").path))
        let listingClient = try SFTPClient(endpoint: server.endpoint, cancellation: SFTPCancellation())
        defer { listingClient.close() }
        XCTAssertEqual(try listingClient.listDirectory(output.appendingPathComponent("目录").path).entries.count, 7)
    }
    @MainActor
    func testLiveControlForwardCanStartAndCancelWithoutClosingMaster() async throws {
        let server = try LoopbackSFTPServer(); defer { server.close() }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SFTPError.local("test socket") }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }; Darwin.close(fd)
        XCTAssertEqual(bound, 0)
        let port = Int(UInt16(bigEndian: address.sin_port))
        let target = try RemoteMonitorTarget(generation: server.endpoint.generation, socketPath: server.endpoint.socketPath, host: "127.0.0.1", port: server.endpoint.port, username: NSUserName())
        let rule = SSHPortForward(kind: .dynamic, listenPort: port)
        let started: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            _ = RemoteToolExecutor.forwarding(target: target, rule: rule, start: true) { continuation.resume(returning: $0) }
        }
        func acceptsConnection() -> Bool {
            let probe = socket(AF_INET, SOCK_STREAM, 0); guard probe >= 0 else { return false }; defer { Darwin.close(probe) }
            var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = UInt16(port).bigEndian
            return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
        }
        _ = try started.get(); XCTAssertTrue(SSHControlSocket.inspect(target.socketPath).isReady); XCTAssertTrue(acceptsConnection())
        let stopped: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
            _ = RemoteToolExecutor.forwarding(target: target, rule: rule, start: false) { continuation.resume(returning: $0) }
        }
        _ = try stopped.get(); XCTAssertTrue(SSHControlSocket.inspect(target.socketPath).isReady); XCTAssertFalse(acceptsConnection())
        let client = try SFTPClient(endpoint: server.endpoint, cancellation: SFTPCancellation()); defer { client.close() }
        XCTAssertFalse(try client.listDirectory(server.root.path).entries.isEmpty)
    }
    @MainActor
    func testLiveProcessTerminationChecksStartIdentityOnIsolatedSSH() async throws {
        let server = try LoopbackSFTPServer(); defer { server.close() }
        let sleeper = Process(); sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleeper.arguments = ["30"]
        try sleeper.run(); defer { if sleeper.isRunning { sleeper.terminate(); sleeper.waitUntilExit() } }
        let target = try RemoteMonitorTarget(generation: server.endpoint.generation, socketPath: server.endpoint.socketPath, host: "127.0.0.1", port: server.endpoint.port, username: NSUserName())
        func execute(_ command: String) async -> Result<Data, ResourceMonitorError> {
            await withCheckedContinuation { continuation in
                _ = RemoteToolExecutor.run(target: target, command: command) { continuation.resume(returning: $0) }
            }
        }
        let bytes = try await execute(RemoteToolCommand.processes).get()
        let entry = try XCTUnwrap(RemoteProcessEntry.parse(bytes).first { $0.pid == Int(sleeper.processIdentifier) })
        let wrong = RemoteProcessEntry(pid: entry.pid, start: entry.start + " changed", user: entry.user, cpu: entry.cpu, memoryKiB: entry.memoryKiB, command: entry.command)
        let rejected = await execute(try RemoteToolCommand.terminate(wrong))
        if case .failure(.commandFailed(66)) = rejected {} else { XCTFail("Changed PID identity must fail closed") }
        XCTAssertTrue(sleeper.isRunning)
        _ = try await execute(RemoteToolCommand.terminate(entry)).get(); sleeper.waitUntilExit()
        XCTAssertFalse(sleeper.isRunning); XCTAssertTrue(SSHControlSocket.inspect(target.socketPath).isReady)
    }
    func testRealAtomicTextSavePreservesModeAndRejectsConcurrentEdit() throws {
        let server = try LoopbackSFTPServer(); defer { server.close() }
        let file = server.root.appendingPathComponent("editable.conf")
        try Data("original".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let client = try SFTPClient(endpoint: server.endpoint, cancellation: SFTPCancellation()); defer { client.close() }
        let snapshot = try client.readSmallFile(SFTPRemotePath(file.path)); XCTAssertTrue(snapshot.atomicSave)
        let saved = try client.saveSmallFile(snapshot, data: Data("updated".utf8))
        XCTAssertEqual(try Data(contentsOf: file), Data("updated".utf8))
        XCTAssertEqual(saved.attributes.permissions.map { $0 & 0o7777 }, 0o640)
        try Data("external".utf8).write(to: file)
        XCTAssertThrowsError(try client.saveSmallFile(saved, data: Data("overwrite".utf8)))
        XCTAssertEqual(try Data(contentsOf: file), Data("external".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: server.root.path).contains { $0.hasPrefix(".docklark-edit-") })
    }
    /// Explicit opt-in: measures local SSH loopback, never a user's configured host.
    func testLoopbackThroughputBenchmark() throws {
        guard ProcessInfo.processInfo.environment["DOCKLARK_SFTP_BENCHMARK"] == "1" else { throw XCTSkip("opt-in loopback throughput benchmark") }
        let server = try LoopbackSFTPServer(); defer { server.close() }
        let inputs = server.root.appendingPathComponent("inputs"), folder = inputs.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data(repeating: 0xA7, count: 64 * 1024 * 1024), hash = SHA256.hash(data: bytes)
        let files = (0..<5).map { folder.appendingPathComponent("file\($0)") }
        for file in files { try bytes.write(to: file) }
        let logger = RuntimeLog.shared, previous = logger.verbosity
        try logger.start(directory: server.root.appendingPathComponent("logs"))
        defer { logger.stop(); logger.setVerbosity(previous) }
        var report: [[String: Any]] = []
        for (mode, count, concurrency, legacy, directory, debug) in [
            ("原逐块串行", 1, 1, true, false, false),
            ("单文件流水线", 1, 1, false, false, false),
            ("3文件并发", 3, 3, false, false, false),
            ("5文件并发", 5, 5, false, false, false),
            ("目录内3并发", 5, 3, false, true, false),
            ("单文件流水线DEBUG", 1, 1, false, false, true)
        ] {
            if let filter = ProcessInfo.processInfo.environment["DOCKLARK_SFTP_BENCHMARK_MODE"], filter != mode { continue }
            logger.setVerbosity(debug ? .debug : .info)
            for upload in [true, false] {
                var speeds: [Double] = []
                for iteration in 0..<3 {
                    let destination = server.root.appendingPathComponent("result-\(report.count)-\(iteration)")
                    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                    let requests: [SFTPTransferRequest]
                    if directory { requests = [upload ? .upload(folder, destination.path) : .download(folder.path, destination)] }
                    else { requests = files.prefix(count).map { upload ? .upload($0, destination.path) : .download($0.path, destination) } }
                    var baselineClient: SFTPClient?
                    defer { baselineClient?.close() }
                    let started = ProcessInfo.processInfo.systemUptime
                    if legacy {
                        let client = try SFTPClient(endpoint: server.endpoint, cancellation: SFTPCancellation()); baselineClient = client
                        for request in requests { try legacyTransfer(request, client: client) }
                        client.close(); baselineClient = nil
                    } else { _ = try run(requests, endpoint: server.endpoint, concurrency: concurrency) }
                    let elapsed = ProcessInfo.processInfo.systemUptime - started
                    speeds.append(Double(bytes.count * count) / elapsed / 1_000_000)
                    for file in files.prefix(count) {
                        let result = directory ? destination.appendingPathComponent("tree/" + file.lastPathComponent) : destination.appendingPathComponent(file.lastPathComponent)
                        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: result, options: .mappedIfSafe)), hash)
                    }
                    try FileManager.default.removeItem(at: destination)
                }
                let row: [String: Any] = ["mode": mode, "direction": upload ? "upload" : "download", "median_MBps": speeds.sorted()[1], "trials_MBps": speeds]
                report.append(row)
                print("SFTP_BENCHMARK " + String(data: try JSONSerialization.data(withJSONObject: row, options: .sortedKeys), encoding: .utf8)!)
            }
        }
        if let destination = ProcessInfo.processInfo.environment["DOCKLARK_SFTP_BENCHMARK_OUTPUT"] {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: destination))
        }
    }
    /// The previous 32 KiB stop-and-wait request pattern, on the same transport,
    /// filesystem protections and publication path used by the new implementation.
    private func legacyTransfer(_ request: SFTPTransferRequest, client: SFTPClient) throws {
        let plan = try client.prepare(request)
        for item in plan.files {
            let path = try plan.path(item), names = try plan.localComponents(item)
            let directory = try plan.localParent.walk(Array(names.dropLast()))
            switch request {
            case .upload:
                let local = try directory.openFile(names.last!)
                let temporary = try SFTPPath.join(SFTPPath.parent(path), ".docklark-\(UUID()).part")
                let handle = try client.createFile(temporary)
                var offset: UInt64 = 0
                while offset < local.size {
                    let data = try local.read(offset: offset, count: Int(min(UInt64(SFTPWire.blockSize), local.size - offset)))
                    try client.write(handle, offset: offset, data: data); offset += UInt64(data.count)
                }
                try local.checkUnchanged(); try client.closeHandle(handle); try client.rename(temporary, to: path)
            case .download:
                let handle = try client.openRead(path), before = try client.attributes(handle: handle)
                let local = try SFTPLocalDownload(directory: directory, name: names.last!)
                var offset: UInt64 = 0
                while offset < before.size! {
                    let data = try client.read(handle, offset: offset, count: Int(min(UInt64(SFTPWire.blockSize), before.size! - offset)))
                    try local.write(data); offset += UInt64(data.count)
                }
                XCTAssertEqual(try client.attributes(handle: handle), before)
                try client.closeHandle(handle); try local.finish()
            }
        }
    }
}
#endif
