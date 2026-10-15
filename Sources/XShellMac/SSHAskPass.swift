import AppKit
import Darwin
import CSafeFiles
import SessionCore

/// The directory contains only an empty, single-use marker; never a password.
@MainActor
final class SSHAskPassContext {
    let directory: URL
    let environment: [String]
    init(profile: ConnectionProfile) throws {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              FileManager.default.isExecutableFile(atPath: executable) else {
            throw ConfigurationError(L10n.text("ssh_ask_pass.unable_to_locate_the_docklark_authentication_helper_rebuild_and"))
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        environment = [
            "\(AppLanguage.environmentKey)=\(L10n.language.rawValue)",
            "SSH_ASKPASS=\(executable)", "SSH_ASKPASS_REQUIRE=force", "DOCKLARK_ASKPASS=1",
            "DOCKLARK_ASKPASS_OWNER=\(getpid())", "DOCKLARK_ASKPASS_DIRECTORY=\(directory.path)",
            "DOCKLARK_PROFILE_ID=\(profile.id.uuidString)", "DOCKLARK_SSH_HOST=\(profile.host)",
            "DOCKLARK_SSH_PORT=\(profile.port)", "DOCKLARK_SSH_USER=\(profile.username)"
        ]
    }
    func close() { try? FileManager.default.removeItem(at: directory) }
    deinit { try? FileManager.default.removeItem(at: directory) }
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
              let id = env["DOCKLARK_PROFILE_ID"].flatMap(UUID.init(uuidString:)),
              let host = env["DOCKLARK_SSH_HOST"], let port = env["DOCKLARK_SSH_PORT"], let user = env["DOCKLARK_SSH_USER"],
              let config = try? SSHLaunchConfiguration(host: host, port: port, username: user, authentication: .password) else {
            return 1
        }
        let prompt = CommandLine.arguments[1]
        guard prompt.utf8.count <= 16384 else { return 1 }
        if env["SSH_ASKPASS_PROMPT"] == "none" { return 0 }
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory) // No second Dock icon, catalog or application window.
        let sshPID = getppid()
        let watchdog = Timer(timeInterval: 0.25, repeats: true) { _ in
            if getppid() != sshPID || !FileManager.default.fileExists(atPath: path) { Darwin.exit(1) }
        }
        RunLoop.main.add(watchdog, forMode: .common)
        defer { watchdog.invalidate() }
        do {
            let answer: String?
            if env["SSH_ASKPASS_PROMPT"] == "confirm" || SSHPasswordPolicy.isHostConfirmation(prompt) {
                application.activate(ignoringOtherApps: true)
                let alert = makeHostConfirmation(prompt: prompt, endpoint: config.endpointLabel)
                answer = alert.runModal() == .alertSecondButtonReturn ? "yes" : nil
            } else {
                var saved: String?
                if SSHPasswordPolicy.isPasswordPrompt(prompt, username: config.username, host: config.host) {
                    let marker = URL(fileURLWithPath: path).appendingPathComponent("password-used").path
                    let fd = Darwin.open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    if fd >= 0 {
                        Darwin.close(fd)
                        let account = SSHCredentialKey.account(id: id, host: config.host, port: config.port, username: config.username)
                        saved = try KeychainPasswords().password(account: account)
                    } else if errno != EEXIST {
                        throw ConfigurationError(L10n.text("ssh_ask_pass.unable_to_initialize_one_time_authentication_state_authentication_was"))
                    }
                }
                if let saved { try SSHPasswordPolicy.validate(saved); answer = saved }
                else { answer = readSecret(prompt: prompt, endpoint: config.endpointLabel) }
            }
            guard let answer, xs_is_ssh_askpass_child(owner, executable) == 1, isPrivateDirectory(path) else { return 1 }
            // This pipe is created and consumed by OpenSSH. Nothing is written to the PTY or a log.
            FileHandle.standardOutput.write(Data((answer + "\n").utf8))
            return 0
        } catch {
            application.activate(ignoringOtherApps: true)
            message(L10n.text("ssh_ask_pass.ssh_authentication_incomplete"), error.localizedDescription)
            return 1
        }
    }

    private static func isPrivateDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
            && info.st_uid == getuid() && (info.st_mode & 0o777) == 0o700
    }
    private static func readSecret(prompt: String, endpoint: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 26))
        let alert = makeSecretPrompt(prompt: prompt, endpoint: endpoint, field: field)
        defer { field.stringValue = "" }
        while alert.runModal() == .alertFirstButtonReturn {
            do { try SSHPasswordPolicy.validate(field.stringValue); return field.stringValue }
            catch { message(L10n.text("ssh_ask_pass.invalid_input"), error.localizedDescription) }
        }
        return nil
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
