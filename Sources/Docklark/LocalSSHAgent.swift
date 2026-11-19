import AppKit
import Darwin
import CSafeFiles
import SessionCore

enum LocalSSHAgentError: Error, LocalizedError {
    case startup, loading(Int32, Bool), identity
    var errorDescription: String? {
        switch self {
        case .startup: toolText("无法启动应用专用 SSH agent。", "Unable to start the application SSH agent.")
        case .loading(let status, let requested): toolText("私钥未能加载到 SSH agent（退出码 \(status)，口令请求：\(requested)）。请核对私钥及其口令。", "Unable to load the private key (exit \(status), passphrase requested: \(requested)). Check the key and its passphrase.")
        case .identity: toolText("私钥与公钥身份核验失败，认证已停止。", "Private/public identity verification failed. Authentication stopped.")
        }
    }
}

struct LocalSSHKeyStorage: SSHKeySecretStorage {
    let vault: LocalCredentialVault
    func privateKey(id: UUID) throws -> Data {
        guard let key = try vault.snapshotSync().keys[id.uuidString] else { throw LocalVaultError.missingKey }
        return key.data
    }
    func savePrivateKey(id: UUID, name: String, data: Data, publicKey: String, passphrase: String, sourcePath: String) throws {
        let key = VaultPrivateKey(id: id, name: name, data: data, publicKey: publicKey, passphrase: passphrase, sourcePaths: [sourcePath])
        try key.validate()
        try vault.updateSync { next in
            guard next.keys[id.uuidString] == nil else { throw LocalVaultError.conflict }
            next.keys[id.uuidString] = key
        }
    }
    func removePrivateKey(id: UUID) throws { try vault.updateSync { $0.keys.removeValue(forKey: id.uuidString) } }
    func passphrase(id: UUID) throws -> String {
        guard let key = try vault.snapshotSync().keys[id.uuidString] else { throw LocalVaultError.missingKey }
        return key.passphrase
    }
    func randomPassphrase() throws -> String { try LocalVaultCipher.random(32).base64EncodedString() }
    func validateMutation() throws { guard try vault.snapshotSync().pendingImport == nil else { throw LocalVaultError.conflict } }
    static func readSource(path: String, id: UUID, name: String, passphrase: String) throws -> VaultPrivateKey {
        let url = URL(fileURLWithPath: path), data = try SSHKeyLibrary.readRegularFile(url, maximumBytes: 1024 * 1024)
        let pub = try SSHKeyLibrary.runKeygen(["-y", "-f", path], input: passphrase + "\n")
        guard try SSHKeyLibrary.readRegularFile(url, maximumBytes: 1024 * 1024) == data else { throw LocalVaultError.conflict }
        let key = VaultPrivateKey(id: id, name: name, data: data, publicKey: String(decoding: pub, as: UTF8.self), passphrase: passphrase, sourcePaths: [path])
        try key.validate(); return key
    }
}

/// A single app-owned agent; the owner helper holds a pipe whose EOF also handles app crashes.
final class LocalSSHAgent: @unchecked Sendable {
    static let shared = LocalSSHAgent()
    private let queue = DispatchQueue(label: "com.docklark.private-agent")
    private var process: Process?
    private var lifetime: Pipe?
    private var directory: URL?
    private var loaded: Set<UUID> = []
    private let executable: String
    @MainActor private var systemObservers: [NSObjectProtocol] = []
    init(executable: String = Bundle.main.executableURL?.path ?? "") { self.executable = executable }
    @MainActor
    func observeSystemTransitions(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
                                  screen: NotificationCenter = DistributedNotificationCenter.default()) {
        guard systemObservers.isEmpty else { return }
        let cleanup: @Sendable (Notification) -> Void = { [weak self] _ in self?.close() }
        systemObservers = [
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: cleanup),
            screen.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: cleanup)
        ]
    }
    static func privatePipe() throws -> Pipe {
        let pipe = Pipe()
        // Foundation Pipe does not set CLOEXEC. Unrelated PTY children must never
        // inherit secret input or keep the agent's owner-lifetime writer alive.
        for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] {
            guard fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw LocalSSHAgentError.startup }
        }
        return pipe
    }
    func prepare(_ key: VaultPrivateKey) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result {
                do { return try self.prepareSync(key) }
                catch { self.closeSync(); throw error }
            }) }
        }
    }
    private func start() throws -> URL {
        if let directory, process?.isRunning == true { return directory }
        closeSync()
        let directory = URL(fileURLWithPath: SSHControlPath.sessionDirectoryPath())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        self.directory = directory
        let owner = Process(), pipe = try Self.privatePipe()
        owner.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        owner.arguments = ["-a", directory.appendingPathComponent("agent").path, executable, "--docklark-agent-owner"]
        owner.environment = ["PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"]
        owner.standardInput = pipe; owner.standardOutput = FileHandle.nullDevice; owner.standardError = FileHandle.nullDevice
        do { try owner.run() } catch { closeSync(); throw error }
        try? pipe.fileHandleForReading.close()
        lifetime = pipe; process = owner
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("agent").path) { return directory }
            guard owner.isRunning else { break }
            usleep(10_000)
        }
        closeSync(); throw LocalSSHAgentError.startup
    }
    private func prepareSync(_ key: VaultPrivateKey) throws -> [String] {
        try key.validate()
        let directory = try start(), socket = directory.appendingPathComponent("agent").path
        let pub = directory.appendingPathComponent(key.id.uuidString + ".pub")
        if !loaded.contains(key.id) {
            let passwordSocket = directory.appendingPathComponent("ask-" + UUID().uuidString.prefix(8)).path
            let server = xs_bridge_listen(passwordSocket)
            guard server >= 0 else { throw LocalVaultError.verification }
            defer { Darwin.close(server); unlink(passwordSocket) }
            let token = UUID().uuidString
            var ownerBytes = [CChar](repeating: 0, count: 4096)
            guard xs_process_executable(getpid(), &ownerBytes, Int32(ownerBytes.count)) > 0 else { throw LocalSSHAgentError.startup }
            let ownerExecutable = String(cString: ownerBytes)
            let child = Process(), input = try Self.privatePipe(), output = try Self.privatePipe()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add"); child.arguments = ["-q", "-"]
            child.environment = ["PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C", "SSH_AUTH_SOCK": socket,
                "SSH_ASKPASS": executable, "SSH_ASKPASS_REQUIRE": "force", "DOCKLARK_AGENT_ASKPASS": "1",
                "DOCKLARK_AGENT_SOCKET": passwordSocket, "DOCKLARK_AGENT_TOKEN": token, "DOCKLARK_AGENT_OWNER": String(getpid()),
                "DOCKLARK_AGENT_OWNER_EXECUTABLE": ownerExecutable]
            child.standardInput = input; child.standardOutput = output; child.standardError = FileHandle.nullDevice
            try child.run()
            try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
            let writer = DispatchGroup(); writer.enter()
            DispatchQueue.global().async {
                defer { try? input.fileHandleForWriting.close(); writer.leave() }
                try? input.fileHandleForWriting.write(contentsOf: key.data)
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            var answered = false
            while child.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                let fd = Darwin.accept(server, nil, nil)
                if fd >= 0 {
                    defer { Darwin.close(fd) }
                    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                    var one: Int32 = 1
                    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                    let peer = xs_bridge_peer_pid(fd)
                    // Both executable identity and ancestry must match this exact ssh-add invocation.
                    guard peer > 1, xs_process_matches_executable(peer, executable) == 1,
                          xs_process_descends_from(peer, child.processIdentifier) == 1 else { continue }
                    var timeout = timeval(tv_sec: 1, tv_usec: 0)
                    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                    var bytes = [UInt8](repeating: 0, count: 128)
                    var request = Data()
                    while request.count < bytes.count, request.last != 10 {
                        let size = Darwin.read(fd, &bytes, bytes.count - request.count)
                        if size < 0, errno == EINTR { continue }
                        guard size > 0 else { break }
                        request.append(contentsOf: bytes.prefix(size))
                    }
                    guard !answered, request == Data((token + "\n").utf8), child.isRunning else { continue }
                    answered = true
                    let secret = Data((key.passphrase + "\n").utf8)
                    _ = secret.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                } else { usleep(10_000) }
            }
            if child.isRunning { child.terminate() }
            child.waitUntilExit(); writer.wait()
            guard child.terminationStatus == 0 else { throw LocalSSHAgentError.loading(child.terminationStatus, answered) }
            // ssh-add accepted the exact bytes. Pin SSH to their corresponding public identity.
            try SSHKeyLibrary.exportData(Data(key.publicKey.utf8), to: pub)
            let verify = Process()
            verify.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add"); verify.arguments = ["-T", pub.path]
            verify.environment = ["SSH_AUTH_SOCK": socket, "PATH": "/usr/bin:/bin"]
            verify.standardInput = FileHandle.nullDevice; verify.standardOutput = FileHandle.nullDevice; verify.standardError = FileHandle.nullDevice
            try verify.run(); verify.waitUntilExit()
            guard verify.terminationStatus == 0 else { closeSync(); throw LocalSSHAgentError.identity }
            loaded.insert(key.id)
        }
        return ["-o", "IdentityAgent=" + socket, "-o", "IdentitiesOnly=yes", "-i", pub.path]
    }
    func close() { queue.sync { closeSync() } }
    private func closeSync() {
        try? lifetime?.fileHandleForWriting.close(); lifetime = nil
        if let process {
            // Closing stdin ends the owner command; ssh-agent then destroys its own in-memory keys.
            for _ in 0..<100 { if !process.isRunning { break }; usleep(10_000) }
            if process.isRunning { process.terminate() }
        }
        process = nil; loaded = []
        if let directory { try? FileManager.default.removeItem(at: directory) }; directory = nil
    }
}

enum VaultAgentHelper {
    static func runIfRequested() -> Int32? {
        let env = ProcessInfo.processInfo.environment
        if CommandLine.arguments.dropFirst() == ["--docklark-agent-owner"] {
            var byte: UInt8 = 0
            while true {
                let count = Darwin.read(STDIN_FILENO, &byte, 1)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { break }
            }
            if let text = env["SSH_AGENT_PID"], let pid = Int32(text),
               xs_process_matches_executable(pid, "/usr/bin/ssh-agent") == 1,
               xs_process_descends_from(pid, getpid()) == 1 { Darwin.kill(pid, SIGTERM) }
            return 0
        }
        guard env["DOCKLARK_AGENT_ASKPASS"] == "1" else { return nil }
        guard let ownerText = env["DOCKLARK_AGENT_OWNER"], let owner = Int32(ownerText),
              xs_process_matches_executable(getppid(), "/usr/bin/ssh-add") == 1,
              xs_process_descends_from(getppid(), owner) == 1,
              let ownerExecutable = env["DOCKLARK_AGENT_OWNER_EXECUTABLE"], xs_process_matches_executable(owner, ownerExecutable) == 1,
              let path = env["DOCKLARK_AGENT_SOCKET"], let token = env["DOCKLARK_AGENT_TOKEN"] else { return 1 }
        let fd = xs_bridge_connect(path); guard fd >= 0 else { return 1 }; defer { Darwin.close(fd) }
        guard xs_bridge_peer_pid(fd) == owner else { return 1 }
        let request = Data((token + "\n").utf8)
        guard request.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == request.count else { return 1 }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 1024)
        while data.count <= 1024 {
            let count = Darwin.read(fd, &bytes, bytes.count)
            guard count > 0 else { break }; data.append(contentsOf: bytes.prefix(count))
            if data.last == 10 { break }
        }
        guard data.count <= 1024, data.last == 10 else { return 1 }
        return data.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) } == data.count ? 0 : 1
    }
}

@MainActor
enum VaultSSHIdentity {
    static func arguments(for profile: ConnectionProfile) async throws -> [String] {
        guard profile.authenticationMethod == .privateKey else { return [] }
        try await LocalVaultController.shared.ensureUnlocked()
        let payload = try await LocalCredentialVault.shared.snapshot()
        let key = profile.managedKeyID.flatMap { payload.keys[$0.uuidString] }
            ?? payload.keys.values.first { $0.sourcePaths.contains(profile.identityFile) }
        let resolved: VaultPrivateKey
        if let key { resolved = key }
        else { resolved = try await LocalVaultController.shared.importExternalKey(path: profile.identityFile) }
        let args = try await LocalSSHAgent.shared.prepare(resolved)
        guard LocalCredentialVault.shared.isUnlocked else { LocalSSHAgent.shared.close(); throw LocalVaultError.locked }
        return args
    }
    static func replacingIdentity(in arguments: [String], with identity: [String]) -> [String] {
        var result: [String] = [], index = 0
        while index < arguments.count {
            if arguments[index] == "-i" { index += 2; continue }
            result.append(arguments[index]); index += 1
        }
        return identity + result
    }
}
