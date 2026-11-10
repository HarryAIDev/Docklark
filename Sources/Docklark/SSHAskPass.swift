import AppKit
import Darwin
import CSafeFiles
import SessionCore

struct SSHAskPassRequest: Codable {
    let capability: UUID
    let generation: UUID
    let nonce: UUID
    let prompt: String
    let kind: String?
}

struct SSHAskPassReply: Codable {
    let endpoint: String
    let password: String?
}

/// The main application alone selects the endpoint and reads the local encrypted vault.
/// A capability permits one saved-password attempt on one registered SSH child.
@MainActor
final class SSHAskPassContext {
    let directory: URL
    let environment: [String]
    let capability = UUID()
    let generation: UUID
    private let bridge: SessionBridge
    private let profile: ConnectionProfile
    private let passwords: any PasswordVault
    private var sshPID: pid_t = 0
    private var usedPassword = false
    private var askedUser = false
    var preventsAutomaticRetry: Bool { usedPassword || askedUser }
    private var nonces: Set<UUID> = []
    private var closed = false
    private var activeAlert: NSAlert?

    init(profile: ConnectionProfile, generation: UUID = UUID(), passwords: any PasswordVault = LocalPasswords.shared) throws {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              FileManager.default.isExecutableFile(atPath: executable) else {
            throw ConfigurationError(L10n.text("ssh_ask_pass.unable_to_locate_the_docklark_authentication_helper_rebuild_and"))
        }
        self.profile = profile; self.generation = generation; self.passwords = passwords
        bridge = try SessionBridge(executable: executable)
        directory = bridge.directory
        environment = [
            "\(AppLanguage.environmentKey)=\(L10n.language.rawValue)",
            "SSH_ASKPASS=\(executable)", "SSH_ASKPASS_REQUIRE=force", "DOCKLARK_ASKPASS=1",
            "DOCKLARK_ASKPASS_OWNER=\(getpid())", "DOCKLARK_ASKPASS_DIRECTORY=\(directory.path)",
            "DOCKLARK_ASKPASS_SOCKET=\(bridge.socketPath)",
            "DOCKLARK_ASKPASS_CAPABILITY=\(capability.uuidString)",
            "DOCKLARK_ASKPASS_GENERATION=\(generation.uuidString)"
        ]
        bridge.onRequest = { [weak self] request, fd, pid in
            guard let self, let auth = request.authentication,
                  xs_validate_askpass_peer(pid, self.sshPID, getpid(), executable) == 1,
                  let token = self.bridge.clientToken(fd) else {
                self?.bridge.finish(fd, exitCode: 1); return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let authorization = try? await self.authorize(auth)
                // A disconnected socket's descriptor may already have been reused by another client.
                guard self.bridge.clientToken(fd) == token else { return }
                guard let authorization, !self.closed,
                      xs_validate_askpass_peer(pid, self.sshPID, getpid(), executable) == 1 else {
                    self.bridge.finish(fd, exitCode: 1); return
                }
                let answer = self.requestAnswer(auth, authorization: authorization, peer: pid, executable: executable)
                guard self.bridge.clientToken(fd) == token else { return }
                guard !self.closed,
                      xs_validate_askpass_peer(pid, self.sshPID, getpid(), executable) == 1,
                      var data = try? JSONEncoder().encode(SSHAskPassReply(endpoint: authorization.endpoint, password: answer)) else {
                    self.bridge.finish(fd, exitCode: 1); return
                }
                data.append(10); self.bridge.finish(fd, response: data)
            }
        }
    }
    func bind(sshPID: pid_t) { if !closed && self.sshPID == 0 { self.sshPID = sshPID } }
    // Identity is checked by the socket handler before entering this policy.
    func authorize(_ request: SSHAskPassRequest) async throws -> SSHAskPassReply? {
        guard !closed, sshPID > 1, request.capability == capability, request.generation == generation,
              request.prompt.utf8.count <= 16384, nonces.count < 32,
              nonces.insert(request.nonce).inserted else { return nil }
        let config = try profile.configuration()
        var saved: String?
        if !usedPassword, request.kind != "confirm", request.kind != "none",
           SSHPasswordPolicy.isPasswordPrompt(request.prompt, username: config.username, host: config.host) {
            usedPassword = true // Consume before reading the vault, including errors/missing entries.
            saved = try await passwords.password(account: profile.credentialAccount)
            guard !closed, sshPID > 1, !Task.isCancelled else { return nil }
            if let saved { try SSHPasswordPolicy.validate(saved) }
        }
        return SSHAskPassReply(endpoint: config.endpointLabel, password: saved)
    }
    private func requestAnswer(_ request: SSHAskPassRequest, authorization: SSHAskPassReply, peer: pid_t, executable: String) -> String? {
        if request.kind == "none" { return "" }
        if let saved = authorization.password { return saved }
        guard activeAlert == nil else { return nil }
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 26))
        let confirmation = request.kind == "confirm" || SSHPasswordPolicy.isHostConfirmation(request.prompt)
        askedUser = true
        let alert = confirmation ? SSHAskPass.makeHostConfirmation(prompt: request.prompt, endpoint: authorization.endpoint) :
            SSHAskPass.makeSecretPrompt(prompt: request.prompt, endpoint: authorization.endpoint, field: field)
        activeAlert = alert
        let watchdog = Timer(timeInterval: 0.25, repeats: true) { [weak self, weak alert] _ in
            MainActor.assumeIsolated {
                guard let self, let alert else { return }
                if self.closed || xs_validate_askpass_peer(peer, self.sshPID, getpid(), executable) != 1 {
                    if NSApp.modalWindow === alert.window { NSApp.abortModal() }
                }
            }
        }
        RunLoop.main.add(watchdog, forMode: .common)
        defer { watchdog.invalidate(); field.stringValue = ""; activeAlert = nil }
        NSApp.activate(ignoringOtherApps: true)
        if confirmation { return alert.runModal() == .alertSecondButtonReturn ? "yes" : nil }
        while alert.runModal() == .alertFirstButtonReturn {
            do { try SSHPasswordPolicy.validate(field.stringValue); return field.stringValue }
            catch { message(L10n.text("ssh_ask_pass.invalid_input"), error.localizedDescription) }
        }
        return nil
    }
    func close() {
        closed = true; sshPID = 0
        if let alert = activeAlert, NSApp.modalWindow === alert.window { NSApp.abortModal() }
        bridge.close()
    }
    isolated deinit { bridge.close() }
}

@MainActor
enum SSHAskPass {
    static var isInvocation: Bool { ProcessInfo.processInfo.environment["DOCKLARK_ASKPASS"] == "1" }

    static func run() -> Int32 {
        let env = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 2,
              let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              let owner = env["DOCKLARK_ASKPASS_OWNER"].flatMap(Int32.init),
              xs_is_ssh_askpass_child(owner, executable) == 1,
              let path = env["DOCKLARK_ASKPASS_DIRECTORY"], isPrivateDirectory(path),
              let socket = env["DOCKLARK_ASKPASS_SOCKET"],
              let capability = env["DOCKLARK_ASKPASS_CAPABILITY"].flatMap(UUID.init(uuidString:)),
              let generation = env["DOCKLARK_ASKPASS_GENERATION"].flatMap(UUID.init(uuidString:)) else { return 1 }
        let prompt = CommandLine.arguments[1]
        guard prompt.utf8.count <= 16384 else { return 1 }
        let request = SSHAskPassRequest(capability: capability, generation: generation, nonce: UUID(),
                                       prompt: prompt, kind: env["SSH_ASKPASS_PROMPT"])
        guard let authorization = authorize(request, socket: socket, owner: owner) else { return 1 }
        if env["SSH_ASKPASS_PROMPT"] == "none" { return 0 }
        guard let answer = authorization.password,
              xs_is_ssh_askpass_child(owner, executable) == 1, isPrivateDirectory(path) else { return 1 }
        // Only OpenSSH consumes this pipe. The helper has no catalog, encrypted vault,
        // AppKit window or independently chosen credential endpoint.
        FileHandle.standardOutput.write(Data((answer + "\n").utf8))
        return 0
    }

    private static func authorize(_ request: SSHAskPassRequest, socket: String, owner: pid_t) -> SSHAskPassReply? {
        let fd = xs_bridge_connect(socket)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard xs_bridge_peer_pid(fd) == owner else { return nil }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard var data = try? JSONEncoder().encode(SessionBridgeRequest(kind: "authenticate", authentication: request)) else { return nil }
        data.append(10)
        guard data.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == data.count else { return nil }
        var response = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        let deadline = ProcessInfo.processInfo.systemUptime + 300
        while response.count < 16384 && ProcessInfo.processInfo.systemUptime < deadline {
            guard getppid() > 1, kill(owner, 0) == 0 else { return nil }
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0 && [EINTR, EAGAIN, EWOULDBLOCK].contains(errno) { continue }
            guard count > 0 else { return nil }
            response.append(contentsOf: bytes.prefix(count))
            if response.last == 10 { return try? JSONDecoder().decode(SSHAskPassReply.self, from: response) }
        }
        return nil
    }

    private static func isPrivateDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
            && info.st_uid == getuid() && (info.st_mode & 0o777) == 0o700
    }
    static func makeHostConfirmation(prompt: String, endpoint: String) -> NSAlert {
        let alert = NSAlert(); alert.messageText = L10n.text("ssh_ask_pass.verify_ssh_host_or_operation")
        alert.informativeText = L10n.text("ssh_ask_pass.n_n_n_nverify_the_host_key_fingerprint_docklark", endpoint, prompt)
        alert.addButton(withTitle: L10n.text("common.cancel")); alert.addButton(withTitle: L10n.text("ssh_ask_pass.confirm_continue"))
        return alert
    }
    static func makeSecretPrompt(prompt: String, endpoint: String, field: NSSecureTextField) -> NSAlert {
        let alert = NSAlert(); alert.messageText = L10n.text("ssh_ask_pass.ssh_authentication_docklark")
        alert.informativeText = L10n.text("ssh_ask_pass.n_n_n_nenter_a_password_private_key_passphrase", endpoint, prompt)
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.text("common.continue")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = field
        return alert
    }
}
