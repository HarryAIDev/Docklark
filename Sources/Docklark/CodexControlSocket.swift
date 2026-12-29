import CSafeFiles
import Darwin
import Foundation

enum CodexControlWire {
    static let directory = "/tmp/docklark-control-\(getuid())"
    static let maximumFrame = 1024 * 1024
    static var executable: String { Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? CommandLine.arguments[0] }

    static func configure(_ fd: Int32, timeout: Int) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1, limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit)))
    }

    private static func receive(_ fd: Int32, count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < count {
                let n = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw WireError("connection_closed_or_timed_out") }
                offset += n
            }
        }
        return data
    }
    static func readFrame(_ fd: Int32, maximum: Int) throws -> Data {
        let header = try receive(fd, count: 4)
        let length = header.reduce(0) { $0 * 256 + Int($1) }
        guard (1...maximum).contains(length) else { throw WireError("invalid_frame_size") }
        return try receive(fd, count: length)
    }
    static func writeFrame(_ data: Data, to fd: Int32) throws {
        guard (1...maximumFrame).contains(data.count) else { throw WireError("invalid_frame_size") }
        var length = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(data)
        try frame.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw WireError("connection_closed_or_timed_out") }; offset += n
            }
        }
    }

    static func exchange(_ request: CodexControlRequest, directory: String = directory,
                         serverExecutable: String = executable) throws -> CodexControlReply {
        let fd = xs_bridge_connect(directory + "/cli.sock")
        guard fd >= 0 else { throw WireError("control_unavailable: open Docklark and enable Agent tab control (智能体标签控制) in Workbench settings") }
        defer { Darwin.close(fd) }
        guard xs_process_matches_executable(xs_bridge_peer_pid(fd), serverExecutable) == 1 else { throw WireError("unexpected_control_server") }
        configure(fd, timeout: 65)
        try writeFrame(JSONEncoder().encode(request), to: fd)
        return try JSONDecoder().decode(CodexControlReply.self, from: readFrame(fd, maximum: maximumFrame))
    }
}

struct WireError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Per-user listener belonging to the running workspace, independent from OpenSSH and askpass.
@MainActor
final class CodexControlSocket {
    private let directory: String
    private let executable: String
    private let router: CodexControlRouter
    private var listener: DispatchSourceRead?
    private var instance = UUID()
    private var lock: Int32 = -1
    private var clients = Set<Int32>()
    private var tasks: [Int32: Task<Void, Never>] = [:]
    private var expiryTimer: Timer?

    init(directory: String = CodexControlWire.directory, executable: String = CodexControlWire.executable, router: CodexControlRouter) {
        self.directory = directory; self.executable = executable; self.router = router
    }
    func start() throws {
        guard listener == nil else { return }
        var info = stat()
        guard (mkdir(directory, 0o700) == 0 || errno == EEXIST),
              lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else { throw WireError("unsafe_control_directory") }
        let lockFD = Darwin.open(directory + "/listener.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw WireError("cannot_open_control_lock") }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lockFD); throw WireError("control_already_running") }
        let path = directory + "/cli.sock"
        do {
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(), unlink(path) == 0 else { throw WireError("unexpected_control_socket_file") }
            } else if errno != ENOENT { throw WireError("cannot_inspect_control_socket") }
            let fd = xs_bridge_listen(path)
            guard fd >= 0 else { throw WireError("cannot_listen_on_control_socket") }
            lock = lockFD
            instance = UUID()
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptClients(fd) } }
            source.setCancelHandler { Darwin.close(fd) }
            listener = source; source.resume()
            expiryTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.router.expireIdle() }
            }
            if let expiryTimer { RunLoop.main.add(expiryTimer, forMode: .common) }
        } catch { Darwin.close(lockFD); throw error }
    }
    func stop() {
        guard listener != nil else { return }
        expiryTimer?.invalidate(); expiryTimer = nil
        listener?.cancel(); listener = nil
        router.releaseAll()
        for task in tasks.values { task.cancel() }
        for fd in clients { Darwin.shutdown(fd, SHUT_RDWR) }
        unlink(directory + "/cli.sock")
        Darwin.close(lock); lock = -1
    }
    private func acceptClients(_ listenerFD: Int32) {
        while listener != nil {
            let fd = Darwin.accept(listenerFD, nil, nil)
            guard fd >= 0 else { return }
            guard clients.count < 32, xs_process_matches_executable(xs_bridge_peer_pid(fd), executable) == 1 else {
                Darwin.close(fd); continue
            }
            // The listener is nonblocking; framing runs off the UI thread on blocking client descriptors.
            _ = fcntl(fd, F_SETFL, 0)
            CodexControlWire.configure(fd, timeout: 5)
            clients.insert(fd)
            let acceptedInstance = instance
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let request = try? JSONDecoder().decode(CodexControlRequest.self, from: CodexControlWire.readFrame(fd, maximum: 256 * 1024))
                Task { @MainActor in
                    tasks[fd] = Task { @MainActor in
                        let reply: CodexControlReply
                        if listener != nil, instance == acceptedInstance, let request { reply = await router.handle(request) }
                        else { reply = .failure("invalid_or_closed_request") }
                        DispatchQueue.global(qos: .userInitiated).async {
                            if let data = try? JSONEncoder().encode(reply) { try? CodexControlWire.writeFrame(data, to: fd) }
                            Task { @MainActor in
                                self.tasks[fd] = nil; self.clients.remove(fd); Darwin.close(fd)
                            }
                        }
                    }
                }
            }
        }
    }
}
