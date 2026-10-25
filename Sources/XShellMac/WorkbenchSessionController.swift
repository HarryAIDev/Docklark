import AppKit
import SessionCore
import SwiftTerm
import UserNotifications

@MainActor
final class WorkbenchSessionController {
    weak var session: SSHSession?
    let store: WorkbenchStore
    let transcript: SessionTranscript
    private var decoder = TerminalTextDecoder()
    private var observedGeneration: UUID?
    private var lastAlerts: [UUID: TimeInterval] = [:]
    private var highlightTask: Task<Void, Never>?
    private var highlightsDirty = false
    private var logTask: Task<Void, Never>?
    private var pendingBytes = 0
    private let matcher = TerminalOutputMatcher()
    private var matchingTask: Task<Void, Never>?
    private var matchingBytes = 0
    private var workflowRunID = UUID()
    private var workflowTimer: Timer?
    private(set) var execution: WorkflowExecution?
    private(set) var logActive = false
    private(set) var logPaused = false
    private(set) var status = ""
    var temporaryHighlightID: UUID?
    var connectionSettings: ConnectionWorkbenchSettings?
    var onChanged: (() -> Void)?
    // Keep modal responses replaceable without dismissing dialogs in another application.
    var approveWorkflowStep: (String, String) -> Bool = { endpoint, text in
        confirm(toolText("执行流程步骤", "Run workflow step"), endpoint + "\n\n" + text, accept: toolText("发送", "Send"))
    }
    var requestWorkflowInput: (String, String) -> (text: String, execute: Bool)? = { endpoint, prompt in
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 400, height: 26))
        let alert = NSAlert(); alert.messageText = prompt.isEmpty ? toolText("输入本次使用的内容", "Enter a value for this run") : prompt
        alert.informativeText = endpoint; alert.accessoryView = field
        alert.addButton(withTitle: toolText("发送并回车", "Send with Return")); alert.addButton(withTitle: toolText("仅发送", "Send only")); alert.addButton(withTitle: toolText("取消", "Cancel"))
        defer { field.stringValue = "" }
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return nil }
        return (field.stringValue, response == .alertFirstButtonReturn)
    }
    init(session: SSHSession, store: WorkbenchStore) {
        self.session = session; self.store = store
        connectionSettings = session.profile.workbench
        transcript = SessionTranscript(directory: store.transcriptDirectory, identifier: session.id)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: WorkbenchStore.changed, object: store)
        settingsChanged()
    }
    isolated deinit {
        highlightTask?.cancel(); workflowTimer?.invalidate()
        let writer = transcript, pending = logTask
        Task { await pending?.value; await writer.stop() }
    }
    @objc func settingsChanged() { scheduleHighlights(); onChanged?() }
    func lifecycleChanged() {
        guard let session else { return }
        if observedGeneration != session.inputGeneration {
            observedGeneration = session.inputGeneration; decoder = TerminalTextDecoder(); lastAlerts = [:]
            stopWorkflow(); stopLogging()
        }
        if session.state == .connected, connectionSettings?.logOnConnect == true, !logActive {
            startLogging()
        }
        if session.state != .connected { stopWorkflow(); stopLogging() }
        onChanged?()
    }
    func consume(_ bytes: [UInt8]) {
        guard let session, session.state == .connected, !session.isTransferring else { return }
        if observedGeneration != session.inputGeneration { lifecycleChanged() }
        scheduleHighlights()
        let events = decoder.consume(bytes).map { TerminalTextEvent(sessionID: session.id, generation: session.inputGeneration, text: $0.text, completeLine: $0.complete) }
        if logActive && !logPaused { appendLog(events.filter(\.completeLine)) }
        matchOutput(events)
    }
    private func matchOutput(_ events: [TerminalTextEvent]) {
        guard let session, !events.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let rules = store.value.alerts.filter { $0.enabled && now - (lastAlerts[$0.id] ?? -.infinity) >= $0.cooldown }
        let wait = execution?.state == .waiting ? execution?.step : nil
        guard !rules.isEmpty || wait?.kind == .waitText || wait?.kind == .waitRegex else { return }
        let count = events.reduce(0) { $0 + $1.text.utf8.count }
        guard matchingBytes + count <= 2 * 1024 * 1024 else { status = toolText("输出过快，匹配队列已满", "Output matching queue is full"); onChanged?(); return }
        matchingBytes += count
        let previous = matchingTask, matcher = matcher, ticket = session.inputGeneration, runID = workflowRunID, stepIndex = execution?.index
        matchingTask = Task { [weak self, weak session] in
            await previous?.value
            let result = await matcher.evaluate(events, rules: rules, wait: wait)
            guard let self else { return }; matchingBytes -= count
            guard let session, session.inputGeneration == ticket, session.state == .connected, !session.isTransferring else { return }
            let now = ProcessInfo.processInfo.systemUptime
            for id in result.alerts {
                guard let rule = store.value.alerts.first(where: { $0.id == id }), rule.enabled,
                      rules.first(where: { $0.id == id }) == rule,
                      now - (lastAlerts[id] ?? -.infinity) >= rule.cooldown else { continue }
                lastAlerts[id] = now; status = rule.name + " · " + session.displayName
                session.activity.recordBell(generation: ticket)
                if rule.notify {
                    let content = UNMutableNotificationContent(); content.title = "Docklark · " + session.displayName; content.body = rule.name
                    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: session.id.uuidString + id.uuidString, content: content, trigger: nil)) { _ in }
                }
            }
            if result.matched, workflowRunID == runID, execution?.index == stepIndex, execution?.state == .waiting {
                execution?.advance(at: now)
                if stepMode, execution?.state != .completed { execution?.pause() }
            }
            driveWorkflow(); onChanged?()
        }
    }
    private func scheduleHighlights() {
        highlightsDirty = true
        guard highlightTask == nil else { return }
        highlightTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled, let session else { return }
            highlightsDirty = false
            let id = temporaryHighlightID ?? connectionSettings?.highlightSetID ?? store.value.defaultHighlightSetID
            let rules = store.value.highlightSets.first { $0.id == id }?.rules.filter(\.enabled) ?? []
            await session.terminal.refreshPersistentHighlights(rules.map {
                TerminalHighlightRule(id: $0.id, pattern: $0.pattern,
                    options: SearchOptions(caseSensitive: $0.caseSensitive, regex: $0.regularExpression), foreground: $0.foreground, background: $0.background)
            })
            highlightTask = nil
            if highlightsDirty { scheduleHighlights() }
        }
    }
    func startLogging() {
        guard let session, session.state == .connected else { return }
        logActive = true; logPaused = false; decoder = TerminalTextDecoder()
        let writer = transcript, generation = session.inputGeneration, timestamps = connectionSettings?.logTimestamps ?? true
        enqueueLog { try await writer.start(generation: generation, timestamps: timestamps) }
        onChanged?()
    }
    func pauseLogging() {
        guard logActive else { return }
        logPaused = true; decoder = TerminalTextDecoder()
        let writer = transcript; enqueueLog { await writer.pause() }; onChanged?()
    }
    func stopLogging() {
        logActive = false; logPaused = false; decoder = TerminalTextDecoder()
        let writer = transcript; enqueueLog { await writer.stop() }; onChanged?()
    }
    func flushTranscript() async { await logTask?.value }
    private func enqueueLog(_ work: @escaping @Sendable () async throws -> Void) {
        let previous = logTask
        logTask = Task { [weak self] in
            await previous?.value
            do { try await work() }
            catch {
                self?.logPaused = true; self?.status = error.localizedDescription; self?.onChanged?()
            }
        }
    }
    private func appendLog(_ events: [TerminalTextEvent]) {
        guard !events.isEmpty else { return }
        let count = events.reduce(0) { $0 + $1.text.utf8.count }
        guard pendingBytes + count <= 2 * 1024 * 1024 else {
            pauseLogging(); status = toolText("日志写入跟不上输出，已暂停记录", "Transcript writer is busy; recording paused"); return
        }
        pendingBytes += count
        let writer = transcript, previous = logTask
        logTask = Task { [weak self] in
            await previous?.value
            do { try await writer.write(events) }
            catch { self?.logPaused = true; self?.status = error.localizedDescription; self?.onChanged?() }
            self?.pendingBytes -= count
        }
    }
    func run(_ workflow: TerminalWorkflow, singleStep: Bool = false) {
        guard let session, session.state == .connected, session.canSendCommands else { return }
        do { try workflow.validate() } catch { status = error.localizedDescription; onChanged?(); return }
        stopWorkflow()
        workflowRunID = UUID()
        var next = WorkflowExecution(workflow: workflow, generation: session.inputGeneration)
        next.begin(at: ProcessInfo.processInfo.systemUptime); execution = next
        stepMode = singleStep
        workflowTimer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.driveWorkflow() } }
        if let workflowTimer { RunLoop.main.add(workflowTimer, forMode: .common) }
        driveWorkflow()
    }
    private var stepMode = false
    func stopWorkflow() { workflowRunID = UUID(); execution?.stop(toolText("已停止", "Stopped")); workflowTimer?.invalidate(); workflowTimer = nil; onChanged?() }
    func continueWorkflow(singleStep: Bool) {
        guard execution?.state == .paused else { return }
        stepMode = singleStep; execution?.begin(at: ProcessInfo.processInfo.systemUptime); driveWorkflow()
    }
    private func driveWorkflow() {
        guard let session, var run = execution else { return }
        let now = ProcessInfo.processInfo.systemUptime
        run.tick(at: now, generation: session.inputGeneration, available: session.state == .connected && session.canSendCommands)
        execution = run
        if run.state == .completed { workflowTimer?.invalidate(); workflowTimer = nil; onChanged?(); return }
        if case .stopped = run.state { workflowTimer?.invalidate(); workflowTimer = nil; onChanged?(); return }
        guard run.state == .running, let step = run.step else { onChanged?(); return }
        let runID = workflowRunID
        // Install the waiting state before any modal dialog or send can reenter the run loop.
        execution?.wait()
        switch step.kind {
        case .waitText, .waitRegex: break
        case .pause: execution?.advance(at: now); if execution?.state != .completed { execution?.pause() }
        case .send, .execute:
            let approved = step.requiresConfirmation != true || approveWorkflowStep(session.endpointLabel, step.text)
            guard approved, workflowRunID == runID, execution?.state == .waiting, execution?.index == run.index, session.inputGeneration == run.generation,
                  session.canSendCommands,
                  session.sendCommand(step.text, execute: step.kind == .execute, expectedGeneration: run.generation, focusTerminal: false) else { stopWorkflow(); return }
            // The next step gets its own deadline, excluding time spent in the prompt or send.
            execution?.advance(at: ProcessInfo.processInfo.systemUptime); if stepMode, execution?.state != .completed { execution?.pause() }
        case .input:
            pauseLogging()
            execution?.pause()
            guard let response = requestWorkflowInput(session.endpointLabel, step.text),
                  workflowRunID == runID, execution?.state == .paused, execution?.index == run.index, session.inputGeneration == run.generation,
                  (try? session.sendInteractiveInput(response.text, execute: response.execute, expectedGeneration: run.generation)) == true else { stopWorkflow(); return }
            execution?.advance(at: ProcessInfo.processInfo.systemUptime); if stepMode, execution?.state != .completed { execution?.pause() }
        }
        if execution?.state == .completed { workflowTimer?.invalidate(); workflowTimer = nil }
        if execution?.state == .running { driveWorkflow() }
        onChanged?()
    }
}
