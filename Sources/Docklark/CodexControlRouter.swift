import AppKit
import CryptoKit
import SessionCore
import SwiftTerm

struct CodexControlRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable { case tabs, claim, screen, send, key, wait, release }
    var action: Action
    var tab: UUID?
    var generation: UUID?
    var task: String?
    var agent: String?
    var lease: UUID?
    var requestID: Int?
    var text: String?
    var enter: Bool?
    var key: String?
    var since: Int?
    var timeoutMs: Int?
}

struct CodexTabInfo: Codable {
    let id, generation, windowID: UUID
    let window: String
    let pane: Int
    let name, title, endpoint, state: String
    let available: Bool
    let controlledBy: String?
    let agent: String?
}

struct CodexControlReply: Codable {
    var ok = true
    var error: String?
    var tabs: [CodexTabInfo]?
    var lease: UUID?
    var nextRequestID: Int?
    var revision: Int?
    var sharedInputCount: Int?
    var screen: TerminalControlScreen?
    var output: String?
    var truncated: Bool?
    var timedOut: Bool?
    var accepted: Int?
    var shellCompletion: Completion?

    struct Completion: Codable {
        let revision, exitCode: Int
    }

    static func failure(_ message: String) -> Self { Self(ok: false, error: message) }
}

/// Only exists while a particular PTY generation is owned. No transcript or receipt goes to disk.
@MainActor
final class CodexControlLease {
    let id = UUID()
    let generation: UUID
    let task: String
    let agent: String
    var lastActivity: ContinuousClock.Instant
    var waiters = 0
    private(set) var revision = 0
    private(set) var sharedInputCount = 0
    private(set) var nextRequestID = 1
    private var lastDigest: SHA256.Digest?
    private var completion: CodexControlReply.Completion?
    private var decoder = TerminalTextDecoder()
    private var chunks: [(revision: Int, data: Data)] = []
    private var byteCount = 0
    private var discardedThrough = -1
    private let maximumBytes = 65536

    init(generation: UUID, task: String, agent: String, now: ContinuousClock.Instant) {
        self.generation = generation; self.task = task; self.agent = agent; lastActivity = now
    }

    func changed() { revision += 1 }
    func sharedInput() { sharedInputCount += 1; changed() }
    func shellCompleted(_ code: Int?) {
        changed()
        completion = code.map { .init(revision: revision, exitCode: $0) }
    }
    func record(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        changed()
        let lines = decoder.consume(bytes).filter(\.complete).map(\.text)
        guard !lines.isEmpty else { return }
        var data = Data((lines.joined(separator: "\n") + "\n").utf8)
        if data.count > maximumBytes {
            data = Data(data.suffix(maximumBytes)); discardedThrough = revision
        }
        chunks.append((revision, data)); byteCount += data.count
        while byteCount > maximumBytes || chunks.count > 256 {
            let removed = chunks.removeFirst()
            discardedThrough = max(discardedThrough, removed.revision)
            byteCount -= removed.data.count
        }
    }

    func observe(_ session: SSHSession, since: Int? = nil) -> CodexControlReply {
        var reply = CodexControlReply(nextRequestID: nextRequestID, revision: revision, sharedInputCount: sharedInputCount,
                                      screen: session.terminal.liveControlScreen(), shellCompletion: completion)
        if let since {
            var data = Data()
            for chunk in chunks where chunk.revision > since { data.append(chunk.data) }
            reply.output = String(decoding: data, as: UTF8.self)
            reply.truncated = since < discardedThrough
        }
        return reply
    }

    func write(_ request: CodexControlRequest, to session: SSHSession) -> CodexControlReply {
        guard let sequence = request.requestID, sequence > 0 else { return .failure("request_id_required") }
        let digest: SHA256.Digest
        switch request.action {
        case .send:
            guard let text = request.text, text.utf8.count <= 32768,
                  !text.isEmpty || request.enter == true,
                  text.unicodeScalars.allSatisfy({ $0.value == 9 || $0.value == 10 || $0.value >= 32 && !(127...159).contains($0.value) })
            else { return .failure("invalid_text") }
            digest = SHA256.hash(data: Data(([0, request.enter == true ? 1 : 0] as [UInt8]) + text.utf8))
        case .key:
            guard let key = request.key, key.utf8.count <= 16 else { return .failure("invalid_key") }
            digest = SHA256.hash(data: Data([2] + key.lowercased().utf8))
        default: return .failure("invalid_operation")
        }
        if sequence == nextRequestID - 1 {
            guard digest == lastDigest else { return .failure("request_id_conflict") }
            return CodexControlReply(nextRequestID: nextRequestID, accepted: sequence)
        }
        if sequence < nextRequestID { return .failure("request_already_accepted") }
        guard sequence == nextRequestID else { return .failure("out_of_sequence_expected_\(nextRequestID)") }
        guard session.canAcceptCodexInput else { return .failure("terminal_busy") }
        let bytes: [UInt8]
        if request.action == .key {
            guard let key = request.key, let encoded = session.terminal.controlKeyBytes(key) else { return .failure("invalid_key") }
            bytes = encoded
        } else {
            var input = Array((request.text ?? "").utf8)
            if input.contains(10), session.terminal.terminalStateSnapshot().bracketedPasteMode {
                input = [27, 91, 50, 48, 48, 126] + input + [27, 91, 50, 48, 49, 126]
            }
            if request.enter == true { input += session.terminal.controlKeyBytes("enter") ?? [13] }
            bytes = input
        }
        guard session.writeCodexInput(bytes, lease: self) else { return .failure("terminal_busy") }
        lastDigest = digest; nextRequestID += 1
        return CodexControlReply(nextRequestID: nextRequestID, accepted: sequence)
    }
}

@MainActor
final class CodexControlRouter {
    private let windows: () -> [SessionWindowController]
    private let now: () -> ContinuousClock.Instant
    init(windows: @escaping () -> [SessionWindowController] = { SessionMoveCoordinator.shared.registeredWorkspaces },
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.windows = windows; self.now = now
    }

    func expireIdle() {
        let timestamp = now()
        for session in windows().flatMap(\.sessions) {
            if let lease = session.codexLease, lease.waiters == 0, timestamp - lease.lastActivity >= .seconds(600) {
                session.endCodexControl()
            }
        }
    }
    func releaseAll() { windows().flatMap(\.sessions).forEach { $0.endCodexControl() } }

    func handle(_ request: CodexControlRequest) async -> CodexControlReply {
        expireIdle()
        let workspaces = windows()
        if request.action == .tabs {
            var tabs: [CodexTabInfo] = []
            for workspace in workspaces {
                for (index, pane) in workspace.layout.panes.enumerated() {
                    for id in pane.tabs {
                        guard let session = workspace.session(id) else { continue }
                        tabs.append(.init(id: id, generation: session.inputGeneration, windowID: workspace.workspaceID,
                            window: workspace.window?.title ?? "", pane: index + 1, name: session.displayName,
                            title: session.tabTitle(showTerminalTitle: workspace.viewPreferences.shows(.terminalTitle)),
                            endpoint: session.state == .local ? "local" : session.monitoringEndpointLabel,
                            state: String(describing: session.state), available: session.canAcceptCodexInput && session.codexLease == nil,
                            controlledBy: session.codexLease?.task, agent: session.codexLease?.agent))
                    }
                }
            }
            return CodexControlReply(tabs: tabs)
        }
        let sessions = workspaces.flatMap(\.sessions)
        if request.action == .claim {
            guard let tab = request.tab, let session = sessions.first(where: { $0.id == tab }),
                  request.generation == session.inputGeneration else { return .failure("tab_or_generation_changed") }
            guard let task = request.task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty,
                  task.utf8.count <= 160, !task.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return .failure("invalid_task_name") }
            // A client-supplied badge never grants authority. Only the lease controls the tab.
            let agent = request.agent?.trimmingCharacters(in: .whitespaces) ?? "AI"
            guard (1...24).contains(agent.count), agent.utf8.count <= 64,
                  agent.first?.isLetter == true,
                  agent.allSatisfy({ $0.isLetter || $0.isNumber || " ._-".contains($0) })
            else { return .failure("invalid_agent_name") }
            guard session.codexLease == nil else { return .failure("tab_already_controlled") }
            guard session.canAcceptCodexInput else { return .failure("terminal_busy") }
            let lease = CodexControlLease(generation: session.inputGeneration, task: task, agent: agent, now: now())
            session.startCodexControl(lease)
            return CodexControlReply(lease: lease.id, nextRequestID: 1, revision: 0, sharedInputCount: 0)
        }
        guard let token = request.lease, let session = sessions.first(where: { $0.codexLease?.id == token }),
              let lease = session.codexLease, lease.generation == session.inputGeneration else { return .failure("lease_ended") }
        lease.lastActivity = now()
        switch request.action {
        case .screen: return lease.observe(session)
        case .send, .key: return lease.write(request, to: session)
        case .release: session.endCodexControl(); return CodexControlReply()
        case .wait:
            guard let since = request.since, (0...lease.revision).contains(since),
                  (0...60000).contains(request.timeoutMs ?? 5000) else { return .failure("invalid_wait") }
            let deadline = ContinuousClock.now + .milliseconds(request.timeoutMs ?? 5000)
            lease.waiters += 1
            defer { lease.waiters -= 1; lease.lastActivity = now() }
            while lease.revision == since && ContinuousClock.now < deadline {
                do { try await Task.sleep(until: min(deadline, .now + .milliseconds(50)), clock: .continuous) }
                catch { return .failure("wait_cancelled") }
                guard session.codexLease === lease else { return .failure("lease_ended") }
            }
            var reply = lease.observe(session, since: since)
            reply.timedOut = lease.revision == since
            return reply
        default: return .failure("invalid_operation")
        }
    }
}
