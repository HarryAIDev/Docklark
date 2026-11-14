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
    @discardableResult
    public static func run(target: RemoteMonitorTarget, command: String, timeout: TimeInterval,
                           maximumBytes: Int, onOutput: ((Data) -> Void)? = nil,
                           completion: @escaping (Result<Data, ResourceMonitorError>) -> Void) -> () -> Void {
        let channel: InteractiveAssetChannel
        if let existing = channels[target.generation], !existing.stopped, existing.target == target { channel = existing }
        else { channel = InteractiveAssetChannel(target: target); channels[target.generation] = channel }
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
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private var timer: DispatchSourceTimer?
    private var deadline = ProcessInfo.processInfo.systemUptime + 12
    private var outgoing = Data()
    private var bootstrap: SSHAssetBootstrap
    private var capture: AITerminalCapture?
    private var identity: [String]?
    private var verifyingNested = false
    private var queue: [Request] = []
    private var active: Request?
    private var stopped = false

    private init(target: RemoteMonitorTarget) {
        self.target = target
        bootstrap = SSHAssetBootstrap(asset: target.interactiveAsset!)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var arguments = Array(target.arguments.dropLast())
        arguments = arguments.map { $0 == "-T" ? "-tt" : ($0 == "RequestTTY=no" ? "RequestTTY=force" : $0) }
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LC_ALL": "C", "LANG": "C",
                               "TERM": "dumb", "SSH_ASKPASS_REQUIRE": "never"]
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        process.terminationHandler = { [weak self] _ in Task { @MainActor in self?.stop(.unavailable("目标独立通道已关闭；请重新进入目标后刷新。")) } }
        do {
            try process.run()
            try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
            for fd in [input.fileHandleForWriting.fileDescriptor, output.fileHandleForReading.fileDescriptor, errors.fileHandleForReading.fileDescriptor] {
                let flags = fcntl(fd, F_GETFL)
                guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw ResourceMonitorError.launchFailed }
            }
            #if canImport(Darwin)
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            #endif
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
        if !outgoing.isEmpty {
            let count = outgoing.withUnsafeBytes { raw in write(input.fileHandleForWriting.fileDescriptor, raw.baseAddress!, min(raw.count, 512)) }
            if count > 0 { outgoing.removeFirst(count) }
            else if count < 0 && errno != EAGAIN && errno != EINTR { stop(.launchFailed); return }
        }
        var bytes = [UInt8](repeating: 0, count: 8192)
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
            if let input = try bootstrap.consume(data) { send(input) }
            if let value = bootstrap.identity {
                identity = value
                if !target.nestedHops.isEmpty {
                    verifyingNested = true; capture = AITerminalCapture(maximumBytes: 4096)
                    send(capture!.commandLine(target.routedCommand(SSHAssetBootstrap.identityCommand)) + "\r")
                } else { deadline = .infinity; startNext() }
            }
        } catch { stop(error as? ResourceMonitorError ?? .invalidTarget) }
    }
    private func startNext() {
        guard !stopped, identity != nil, !verifyingNested, capture == nil, active == nil, !queue.isEmpty else { return }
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
        timer?.cancel(); timer = nil; outgoing = Data(); capture = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [process] in if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) } }
        }
        try? output.fileHandleForReading.close(); try? errors.fileHandleForReading.close()
        let requests = (active.map { [$0] } ?? []) + queue; active = nil; queue = []
        for request in requests { request.completion(.failure(error)) }
    }
}
