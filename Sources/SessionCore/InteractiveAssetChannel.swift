import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One app-owned, invisible PTY on the already authenticated KoKo connection.
/// It has its own input pipe: no byte ever goes to the user's terminal. Requests
/// share a serial queue, a verified asset identity and a target generation.
@MainActor
public final class InteractiveAssetChannel {
    private static var channels: [UUID: InteractiveAssetChannel] = [:]
    public static func invalidate(_ generation: UUID) {
        channels.removeValue(forKey: generation)?.stop(.cancelled)
    }

    /// A restored PTY is only a hint (e.g. an SSH escape can also leave raw mode).
    /// Ask the local master before releasing this generation's private client.
    /// Only the actual SSH process exit can switch the terminal back to its shell.
    public static func releaseIfPrimaryClosed(_ generation: UUID) {
        guard let channel = channels[generation], !channel.stopped, channel.primaryCheck == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= channel.nextPrimaryCheck else { return }
        channel.nextPrimaryCheck = now + 5
        let socket = channel.target.socketPath
        guard SSHControlSocket.inspect(socket).isReady else { return }
        let args = ["-F", "/dev/null", "-S", socket, "-O", "channels", "-o", "BatchMode=yes",
                    "-o", "ProxyCommand=/usr/bin/false", "--", "localhost"]
        channel.primaryCheck = MonitorProcess(executable: "/usr/bin/ssh", arguments: args, timeout: 2) { [weak channel] result in
            guard let channel, channels[generation] === channel, !channel.stopped else { return }
            channel.primaryCheck = nil
            guard case .success(let report) = result, onlyMultiplexedSessions(report) else { return }
            RuntimeLog.shared.record(.info, "ssh", "primary_session_closed", fields: ["generation": generation.uuidString])
            invalidate(generation)
        }
    }

    /// OpenSSH reports cc -1 for the primary session and a nonnegative
    /// control channel for each mux session. Ignore empty or unfamiliar reports.
    nonisolated static func onlyMultiplexedSessions(_ report: Data) -> Bool {
        let lines = String(decoding: report, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard lines.first == "The following connections are open:" else { return false }
        var found = false
        for line in lines.dropFirst() where line.contains("client-session") || line.contains("[session]") {
            let fields = line.split(separator: " ")
            guard fields.count > 3, fields[1] == "client-session", fields[3] == "[session]",
                  let cc = fields.firstIndex(of: "cc"), cc + 1 < fields.count,
                  let control = Int(fields[cc + 1]), control >= 0 else { return false }
            found = true
        }
        return found
    }

    @discardableResult
    public static func run(target: RemoteMonitorTarget, command: String, timeout: TimeInterval,
                           maximumBytes: Int, onOutput: ((Data) -> Void)? = nil,
                           completion: @escaping (Result<Data, ResourceMonitorError>) -> Void) -> () -> Void {
        let channel: InteractiveAssetChannel
        if let existing = channels[target.generation], !existing.stopped, existing.target == target { channel = existing }
        else {
            channels.removeValue(forKey: target.generation)?.stop(.cancelled)
            channel = InteractiveAssetChannel(target: target); channels[target.generation] = channel
        }
        let id = UUID()
        guard channel.queue.count < 32 else {
            DispatchQueue.main.async { completion(.failure(.unavailable("目标查询队列已满，请稍后刷新。"))) }; return {}
        }
        channel.queue.append(Request(id: id, command: command, timeout: timeout, maximumBytes: maximumBytes, onOutput: onOutput, completion: completion))
        channel.startNext()
        return { [weak channel] in channel?.cancel(id) }
    }
    private struct Request {
        let id: UUID
        let command: String
        let timeout: TimeInterval
        let maximumBytes: Int
        let onOutput: ((Data) -> Void)?
        let completion: (Result<Data, ResourceMonitorError>) -> Void
    }
    private let target: RemoteMonitorTarget
    private let process = Process()
    private let output = Pipe(), errors = Pipe()
    private var inputMaster: FileHandle?
    private var inputSlave: FileHandle?
    private var timer: DispatchSourceTimer?
    private var primaryCheck: MonitorProcess?
    private var nextPrimaryCheck: TimeInterval = 0
    private var deadline = ProcessInfo.processInfo.systemUptime + 12
    private var outgoing = Data()
    private var bootstrap: SSHAssetBootstrap?
    private var capture: AITerminalCapture?
    private var identity: [String]?
    private var verifyingNested = false
    private var verifyingEntry = false
    private var queue: [Request] = []
    private var active: Request?
    private var stopped = false

    private init(target: RemoteMonitorTarget) {
        self.target = target
        bootstrap = target.interactiveAsset.map { SSHAssetBootstrap(asset: $0) }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var arguments = Array(target.arguments.dropLast())
        arguments = arguments.map { $0 == "-T" ? "-tt" : ($0 == "RequestTTY=no" ? "RequestTTY=force" : $0) }
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LC_ALL": "C", "LANG": "C",
                               "TERM": "dumb", "SSH_ASKPASS_REQUIRE": "never"]
        process.standardOutput = output; process.standardError = errors
        process.terminationHandler = { [weak self] _ in Task { @MainActor in self?.stop(.unavailable("目标独立通道已关闭；请重新进入目标后刷新。")) } }
        do {
            // OpenSSH multiplexing obtains the new PTY modes from the client's
            // stdin. A pipe makes the MASTER print tcgetattr diagnostics into
            // the user's terminal. Supply a real local tty without sharing it.
            var master: Int32 = -1, slave: Int32 = -1
            guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw ResourceMonitorError.launchFailed }
            inputMaster = FileHandle(fileDescriptor: master, closeOnDealloc: true)
            inputSlave = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
            process.standardInput = inputSlave
            try process.run()
            try? inputSlave?.close(); inputSlave = nil
            try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
            for fd in [master, output.fileHandleForReading.fileDescriptor, errors.fileHandleForReading.fileDescriptor] {
                let flags = fcntl(fd, F_GETFL)
                guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw ResourceMonitorError.launchFailed }
            }
            if bootstrap == nil {
                verifyingEntry = true; capture = AITerminalCapture(maximumBytes: 4096)
                send(capture!.commandLine(SSHAssetBootstrap.identityCommand) + "\r")
            }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20))
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.poll() } }
            self.timer = timer; timer.resume()
        } catch { Task { @MainActor [weak self] in self?.stop(.launchFailed) } }
    }
    private func send(_ text: String) { outgoing.append(contentsOf: text.utf8) }
    private func poll() {
        guard !stopped else { return }
        if ProcessInfo.processInfo.systemUptime >= deadline {
            stop(.unavailable(identity == nil ? "未能在堡垒机独立通道确认目标；可能需要选账户、额外认证或服务器不支持并行通道。" : "目标查询超时，已关闭采集通道；用户终端不受影响。")); return
        }
        if !outgoing.isEmpty, let inputMaster {
            let count = outgoing.withUnsafeBytes { raw in write(inputMaster.fileDescriptor, raw.baseAddress!, min(raw.count, 512)) }
            if count > 0 { outgoing.removeFirst(count) }
            else if count < 0 && errno != EAGAIN && errno != EINTR { stop(.launchFailed); return }
        }
        var bytes = [UInt8](repeating: 0, count: 8192)
        // A mux client switches its tty to raw mode. Drain any startup echo as
        // well; it belongs to this private input tty, never to command output.
        if let inputMaster {
            for _ in 0..<8 { if read(inputMaster.fileDescriptor, &bytes, bytes.count) <= 0 { break } }
        }
        for _ in 0..<32 {
            let count = read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
            guard count > 0 else { break }
            consume(Data(bytes.prefix(count)))
            if stopped { return }
        }
        // Never put remote diagnostic text or terminal contents in runtime logs.
        for _ in 0..<8 { if read(errors.fileHandleForReading.fileDescriptor, &bytes, bytes.count) <= 0 { break } }
    }
    private func consume(_ data: Data) {
        if capture != nil {
            let visible = capture?.consume(data) ?? Data()
            if !verifyingNested, let active, !visible.isEmpty { active.onOutput?(visible) }
            guard let result = capture?.result else { return }
            capture = nil
            if result.truncated { stop(.outputLimit); return }
            if verifyingEntry {
                verifyingEntry = false
                let fields = result.output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
                guard result.exitCode == 0, fields.count == 4, !fields[0].isEmpty, fields[1] == target.username, !fields[3].isEmpty else {
                    stop(.unavailable("无法核实直连入口的独立 Shell；未沿此路径执行后续查询。")); return
                }
                identity = fields; verifyNestedOrStart(); return
            }
            if verifyingNested {
                verifyingNested = false
                let fields = result.output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
                guard result.exitCode == 0, fields.count == 4, !fields[0].isEmpty, !fields[3].isEmpty,
                      target.nestedHops.last?.username.map({ $0 == fields[1] }) ?? true else {
                    stop(.unavailable("无法核实二次 SSH 的独立目标通道；需要该路径已有可用密钥和受信任主机指纹。未回退查询上一台机器。")); return
                }
                identity = fields; deadline = .infinity; startNext(); return
            }
            if let active {
                self.active = nil
                deadline = .infinity
                let response: Result<Data, ResourceMonitorError> = result.exitCode == 0
                    ? .success(Data(result.output.utf8)) : .failure(.commandFailed(Int32(result.exitCode)))
                active.completion(response)
                startNext()
            }
            return
        }
        guard identity == nil else { return }
        do {
            if let input = try bootstrap?.consume(data) { send(input) }
            if let value = bootstrap?.identity {
                identity = value
                verifyNestedOrStart()
            }
        } catch { stop(error as? ResourceMonitorError ?? .invalidTarget) }
    }
    private func verifyNestedOrStart() {
        if !target.nestedHops.isEmpty {
            verifyingNested = true; capture = AITerminalCapture(maximumBytes: 4096)
            send(capture!.commandLine(target.routedCommand(SSHAssetBootstrap.identityCommand)) + "\r")
        } else { deadline = .infinity; startNext() }
    }
    private func startNext() {
        guard !stopped, identity != nil, !verifyingEntry, !verifyingNested, capture == nil, active == nil, !queue.isEmpty else { return }
        let request = queue.removeFirst(); active = request
        let guardCommand = SSHAssetBootstrap.guardCommand(identity!)
        capture = AITerminalCapture(maximumBytes: request.maximumBytes)
        // Always isolate scripts in a subshell, including scripts containing exit.
        let command = target.routedCommand(guardCommand + request.command)
        send(capture!.commandLine(command) + "\r")
        deadline = ProcessInfo.processInfo.systemUptime + max(1, request.timeout)
    }
    private func cancel(_ id: UUID) {
        if active?.id == id { stop(.cancelled) }
        else if let index = queue.firstIndex(where: { $0.id == id }) {
            let request = queue.remove(at: index); request.completion(.failure(.cancelled))
        }
    }
    private func stop(_ error: ResourceMonitorError) {
        guard !stopped else { return }; stopped = true
        primaryCheck?.cancel(); primaryCheck = nil
        timer?.cancel(); timer = nil; outgoing = Data(); capture = nil
        try? inputMaster?.close(); inputMaster = nil
        try? inputSlave?.close(); inputSlave = nil
        if process.isRunning {
            process.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [process] in if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) } }
        }
        try? output.fileHandleForReading.close(); try? errors.fileHandleForReading.close()
        let requests = (active.map { [$0] } ?? []) + queue; active = nil; queue = []
        for request in requests { request.completion(.failure(error)) }
    }
}
