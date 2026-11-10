import Foundation
import Darwin
import CSafeFiles
import SessionCore

struct SessionBridgeRequest: Codable {
    let kind: String
    var invocation: ManualSSHInvocation? = nil
    var ticket: UUID? = nil
    var authentication: SSHAskPassRequest? = nil
}

/// Private, local control channel. Terminal output can never impersonate an event.
@MainActor
final class SessionBridge {
    let directory: URL
    let directoryPath: String
    let socketPath: String
    let executable: String
    private let listener: Int32
    private var source: DispatchSourceRead?
    private var clients: [Int32: (source: DispatchSourceRead, data: Data, received: Bool, token: UUID)] = [:]
    var onRequest: ((SessionBridgeRequest, Int32, pid_t) -> Void)?
    var onClientClosed: ((Int32) -> Void)?

    init(executable: String) throws {
        self.executable = executable
        directoryPath = SSHControlPath.sessionDirectoryPath()
        directory = URL(fileURLWithPath: directoryPath, isDirectory: true)
        socketPath = directoryPath + "/control"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        listener = xs_bridge_listen(socketPath)
        guard listener >= 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw ConfigurationError(L10n.text("session_bridge.unable_to_create_the_local_terminal_control_channel"))
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        self.source = source
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptClients() } }
        let fd = listener
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    func close() {
        onClientClosed = nil; onRequest = nil
        for fd in Array(clients.keys) { finish(fd, exitCode: 130) }
        source?.cancel(); source = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func acceptClients() {
        while true {
            let fd = Darwin.accept(listener, nil, nil)
            guard fd >= 0 else { return }
            guard clients.count < 16, xs_bridge_peer_pid(fd) > 1 else { Darwin.close(fd); continue }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC); _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            clients[fd] = (read, Data(), false, UUID())
            read.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.receive(fd) } }
            read.setCancelHandler { Darwin.close(fd) }
            read.resume()
        }
    }

    private func receive(_ fd: Int32) {
        guard var client = clients[fd] else { return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.read(fd, &bytes, bytes.count)
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0, !client.received else {
            finish(fd, exitCode: 130); onClientClosed?(fd); return
        }
        client.data.append(contentsOf: bytes.prefix(count))
        guard client.data.count <= 1024 * 1024 else { finish(fd, exitCode: 1); return }
        clients[fd] = client
        guard client.data.last == 10 else { return }
        guard let request = try? JSONDecoder().decode(SessionBridgeRequest.self, from: client.data) else {
            finish(fd, exitCode: 1); return
        }
        clients[fd]?.received = true
        onRequest?(request, fd, xs_bridge_peer_pid(fd))
    }

    func finish(_ fd: Int32, exitCode: Int32) {
        finish(fd, response: Data("\(exitCode)\n".utf8))
    }
    func clientToken(_ fd: Int32) -> UUID? { clients[fd]?.token }
    func finish(_ fd: Int32, response: Data) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        _ = response.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        client.source.cancel()
    }

    func connectionArguments(_ arguments: [String], ticket: UUID) -> [String] {
        let callback = [executable, "--docklark-connected", socketPath, ticket.uuidString]
            .map(Self.shellQuote).joined(separator: " ").replacingOccurrences(of: "%", with: "%%")
        // These fixed options precede profile defaults (PermitLocalCommand=no).
        return ["-o", "PermitLocalCommand=yes", "-o", "LocalCommand=\(callback)"] + arguments
    }

    func shellEnvironment(_ environment: [String: String]) throws -> [String: String] {
        let bin = directory.appendingPathComponent("bin", isDirectory: true)
        let startup = directory.appendingPathComponent("zsh", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: startup, withIntermediateDirectories: true)
        let script = "#!/bin/sh\nexec \(Self.shellQuote(executable)) --docklark-ssh \(Self.shellQuote(socketPath)) \"$@\"\n"
        let shim = bin.appendingPathComponent("ssh")
        try script.write(to: shim, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shim.path)
        let original = environment["ZDOTDIR"] ?? environment["HOME"] ?? NSHomeDirectory()
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            var contents = ""
            if file == ".zshenv" { contents += "typeset -g DOCKLARK_USER_ZDOTDIR=\(Self.shellQuote(original))\n" }
            contents += "ZDOTDIR=$DOCKLARK_USER_ZDOTDIR\n[[ ! -r $ZDOTDIR/\(file) ]] || source $ZDOTDIR/\(file)\n"
            contents += "DOCKLARK_USER_ZDOTDIR=${ZDOTDIR:-$HOME}\n"
            if file == ".zlogin" {
                contents += "export ZDOTDIR=$DOCKLARK_USER_ZDOTDIR\nexport PATH=\(Self.shellQuote(bin.path)):$PATH\nrehash\n"
                contents += ShellIntegrationScripts.zsh + "\n"
            } else { contents += "export ZDOTDIR=\(Self.shellQuote(startup.path))\n" }
            try contents.write(to: startup.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        var result = environment
        result["ZDOTDIR"] = startup.path
        result["PATH"] = bin.path + ":" + (result["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        return result
    }

    static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

/// Invoked before NSApplication/single-instance setup. No catalog, credential vault or log access.
enum SessionBridgeHelper {
    static func runIfRequested() -> Int32? {
        let args = CommandLine.arguments
        guard args.count >= 3 else { return nil }
        if args[1] == "--docklark-connected", args.count == 4, let ticket = UUID(uuidString: args[3]) {
            return exchange(SessionBridgeRequest(kind: "connected", ticket: ticket), path: args[2])
        }
        guard args[1] == "--docklark-ssh" else { return nil }
        let sshArguments = Array(args.dropFirst(3))
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1,
              tcgetpgrp(STDIN_FILENO) == getpgrp(), ManualSSHInvocation.isInteractiveCandidate(sshArguments) else {
            return nativeSSH(sshArguments)
        }
        // -G performs SSH's own option/alias resolution without a network connection.
        let resolver = Process(), output = Pipe()
        resolver.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        resolver.arguments = ["-G"] + sshArguments
        resolver.standardOutput = output; resolver.standardError = FileHandle.nullDevice
        do { try resolver.run() } catch { return nativeSSH(sshArguments) }
        let data = output.fileHandleForReading.readDataToEndOfFile(); resolver.waitUntilExit()
        guard resolver.terminationStatus == 0, data.count <= 1024 * 1024,
              let invocation = ManualSSHInvocation(arguments: sshArguments, directory: FileManager.default.currentDirectoryPath,
                  resolvedConfiguration: String(decoding: data, as: UTF8.self), environment: ProcessInfo.processInfo.environment) else { return nativeSSH(sshArguments) }
        return exchange(SessionBridgeRequest(kind: "ssh", invocation: invocation), path: args[2])
    }

    private static func exchange(_ request: SessionBridgeRequest, path: String) -> Int32 {
        let fd = xs_bridge_connect(path)
        guard fd >= 0 else {
            FileHandle.standardError.write(Data(L10n.text("session_bridge.docklark_the_local_session_is_closed_no_connection_was").utf8)); return 1
        }
        defer { Darwin.close(fd) }
        guard var data = try? JSONEncoder().encode(request) else { return 1 }; data.append(10)
        // JSON escaping can expand an otherwise valid environment. Keep native
        // execution semantics when the bounded control channel cannot carry it.
        if data.count > 1024 * 1024, let invocation = request.invocation { return nativeSSH(invocation.arguments) }
        let sent = data.withUnsafeBytes { bytes -> Bool in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }; offset += count
            }
            return true
        }
        guard sent else { return 1 }
        var response = [UInt8](), byte: UInt8 = 0
        while response.count < 16 {
            let count = Darwin.read(fd, &byte, 1)
            if count < 0 && errno == EINTR { continue }
            guard count == 1 else { return 130 }
            if byte == 10 { return Int32(String(decoding: response, as: UTF8.self)) ?? 1 }
            response.append(byte)
        }
        return 1
    }

    private static func nativeSSH(_ arguments: [String]) -> Int32 {
        let strings = (["/usr/bin/ssh"] + arguments).map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var argv = strings + [nil]
        _ = argv.withUnsafeMutableBufferPointer { execv("/usr/bin/ssh", $0.baseAddress!) }
        return 127
    }
}
