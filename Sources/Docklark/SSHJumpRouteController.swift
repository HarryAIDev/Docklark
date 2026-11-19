import Foundation
import Darwin
import SessionCore

/// Each hop owns its own SSH process, socket and endpoint-bound AskPass capability.
/// Later processes may only forward through a previously authenticated master.
@MainActor
final class SSHJumpRouteController {
    private struct Hop {
        let profile: ConnectionProfile
        let process: Process
        let directory: SSHMultiplexingDirectory
        let authentication: SSHAskPassContext
    }
    private var hops: [Hop] = []
    private var closed = false
    private let knownHostsFile: URL?
    init(knownHostsFile: URL? = nil) { self.knownHostsFile = knownHostsFile }
    var onStage: ((String) -> Void)?
    func prepare(_ profiles: [ConnectionProfile], passwords: any PasswordVault,
                 preparePasswordAccess: ((String) async throws -> Bool)?) async throws {
        do {
            for original in profiles.dropLast() {
                try Task.checkCancellation()
                guard !closed else { throw CancellationError() }
                onStage?(original.name + " · " + original.host)
                if original.authenticationMethod == .password, let preparePasswordAccess,
                   !(try await preparePasswordAccess(original.credentialAccount)) { throw CancellationError() }
                try Task.checkCancellation(); guard !closed else { throw CancellationError() }
                var profile = original
                var options = profile.sshOptions ?? ConnectionOptions(); options.forwards = nil; profile.sshOptions = options
                let configuration = try profile.configuration(), generation = UUID()
                let directory = try SSHMultiplexingDirectory(generation: generation)
                let authentication = try SSHAskPassContext(profile: profile, generation: generation, passwords: passwords)
                let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                var args = configuration.arguments
                if profile.authenticationMethod == .privateKey, passwords is LocalPasswords {
                    let identity = try await VaultSSHIdentity.arguments(for: profile)
                    guard !closed, !Task.isCancelled else { throw CancellationError() }
                    args = VaultSSHIdentity.replacingIdentity(in: args, with: identity)
                }
                args.removeAll { $0 == "-tt" }
                args = ["-N"] + RemoteMetricsCommand.masterOptions(socketPath: directory.socketPath) + args
                if let knownHostsFile { args = ["-o", "UserKnownHostsFile=" + knownHostsFile.path] + args }
                if let previous = hops.last { args = Self.proxyArguments(via: previous.profile, socket: previous.directory.socketPath, to: profile) + args }
                process.arguments = args
                var environment = ProcessInfo.processInfo.environment
                for key in Array(environment.keys) where key.hasPrefix("SSH_ASKPASS") || key.hasPrefix("DOCKLARK_") { environment.removeValue(forKey: key) }
                for entry in authentication.environment {
                    let pair = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    environment[String(pair[0])] = String(pair[1])
                }
                process.environment = environment
                process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { authentication.close(); directory.close(); throw error }
                authentication.bind(sshPID: process.processIdentifier)
                let hop = Hop(profile: profile, process: process, directory: directory, authentication: authentication)
                hops.append(hop)
                let deadline = ProcessInfo.processInfo.systemUptime + Double(options.connectTimeout ?? 15) + 60
                while !SSHControlSocket.inspect(directory.socketPath).isReady {
                    try Task.checkCancellation()
                    guard !closed, process.isRunning else { throw ConfigurationError("跳板认证或转发失败 / Jump authentication or forwarding failed: " + profile.name) }
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw ConfigurationError("跳板连接超时 / Jump host timed out: " + profile.name) }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
        } catch { close(); throw error }
    }
    func destinationArguments(_ destination: ConnectionProfile) -> [String] {
        guard let hop = hops.last else { return [] }
        return Self.proxyArguments(via: hop.profile, socket: hop.directory.socketPath, to: destination)
    }
    static func proxyArguments(via hop: ConnectionProfile, socket: String, to destination: ConnectionProfile) -> [String] {
        let target = destination.host.contains(":") ? "[\(destination.host)]:\(destination.port)" : "\(destination.host):\(destination.port)"
        let arguments = ["/usr/bin/ssh", "-F", "/dev/null", "-S", socket, "-o", "ControlMaster=no", "-o", "BatchMode=yes",
            "-o", "ProxyCommand=/usr/bin/false", "-o", "StrictHostKeyChecking=yes", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-W", target, "-p", String(hop.port), "-l", hop.username, hop.host]
        return ["-o", "ProxyCommand=" + arguments.map(SessionBridge.shellQuote).joined(separator: " ")]
    }
    func close() {
        closed = true
        for hop in hops.reversed() {
            hop.authentication.close()
            if hop.process.isRunning { hop.process.terminate() }
            hop.directory.close()
        }
        hops = []
    }
    isolated deinit {
        for hop in hops.reversed() { hop.authentication.close(); if hop.process.isRunning { hop.process.terminate() }; hop.directory.close() }
    }
}
