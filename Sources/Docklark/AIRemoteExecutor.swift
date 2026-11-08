import AppKit
import SessionCore

@MainActor
final class AIRemoteExecutor {
    weak var workspace: SessionWindowController?
    private var foregroundTargets = Set<String>()
    private var taskShells: [String: AITerminalContext] = [:]
    init(workspace: SessionWindowController) { self.workspace = workspace }
    private func key(_ target: AITerminalTarget) -> String { target.sessionID.uuidString + ":" + target.generation.uuidString }
    func beginTask(_ target: AITerminalTarget) { taskShells[key(target)] = nil }
    private func session(_ target: AITerminalTarget) throws -> SSHSession {
        guard let workspace, workspace.workspaceID == target.workspaceID,
              let session = workspace.session(target.sessionID), session.inputGeneration == target.generation, session.canOpenSFTP else {
            throw AIError.toolDenied("目标会话已断开或发生变化；请重新选择查询范围。")
        }
        return session
    }
    func resolveDirectory(_ target: AITerminalTarget) async throws -> AITerminalContext {
        let context = try await captureContext(target)
        taskShells[key(target)] = context
        return context
    }
    private func captureContext(_ target: AITerminalTarget) async throws -> AITerminalContext {
        let current = try session(target)
        if foregroundTargets.contains(key(target)) {
            return try await current.readAIContextFromTerminal(generation: target.generation)
        }
        do { return try await readProcessContext(target) }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation(); _ = try session(target)
            // A bastion may deny exec requests or expose only the outer ssh
            // process. Confirm readiness once before probing that same PTY.
            let alert = NSAlert(); alert.messageText = "在当前终端识别目标机器"
            alert.informativeText = "连接入口：" + target.endpoint + "\n\n此连接无法通过后台通道确认前台目录（堡垒机、二次 SSH 等连接可能如此）。\n请确认当前终端已登录目标机器，并停在空闲的 Bash、Zsh 或兼容 sh 提示符。随后会在这个终端执行只读的目录、主机、用户和终端查询；后续 AI 命令也在这里执行。请勿在密码输入、堡垒机菜单或正在运行的程序中继续。"
            alert.addButton(withTitle: "已在目标 Shell，继续"); alert.addButton(withTitle: "取消")
            guard await approve(alert) else { throw AIError.toolDenied("未在当前终端识别目标。请进入目标机器的空闲 Shell 后重试；本轮未执行查询。") }
            try Task.checkCancellation()
            let context = try await session(target).readAIContextFromTerminal(generation: target.generation)
            _ = try session(target); foregroundTargets.insert(key(target))
            return context
        }
    }
    private func readProcessContext(_ target: AITerminalTarget) async throws -> AITerminalContext {
        let current = try session(target), channel = try current.prepareConnectionChannel().target
        let operation = AIRemoteOperation()
        let data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.continuation = continuation
                if Task.isCancelled { operation.finish(.failure(CancellationError())); return }
                operation.cancel = RemoteToolExecutor.run(target: channel, command: AITerminalContext.command, timeout: 5, maximumBytes: 16384) { result in operation.finish(result.mapError { $0 as Error }) }
            }
        } onCancel: { Task { @MainActor in operation.cancel?(); operation.finish(.failure(CancellationError())) } }
        try Task.checkCancellation(); _ = try session(target)
        return try AITerminalContext.decode(data)
    }
    private func verifiedContext(_ target: AITerminalTarget) async throws -> AITerminalContext {
        let foreground = try await captureContext(target)
        try Task.checkCancellation(); _ = try session(target)
        guard foreground.acceptsCommands == true, ["bash", "zsh", "sh", "dash", "ksh"].contains(foreground.process) else {
            throw AIError.toolDenied("当前终端正在运行 " + foreground.process + "。请回到空闲的 Bash、Zsh 或兼容 sh 的提示符后再执行 AI 命令。")
        }
        if let bound = taskShells[key(target)], !bound.isSameShell(as: foreground) {
            throw AIError.toolDenied("当前终端的目标机器、用户或 Shell 已切换，已停止本轮操作。请针对新的目标重新提问。")
        }
        taskShells[key(target)] = foreground
        return foreground
    }
    func execute(_ call: AIToolCall, target: AITerminalTarget, directory: String, requireConfirmation: Bool = false) async throws -> AIToolRecord {
        let current = try session(target)
        let command = try AIToolPolicy.command(for: call, root: directory)
        let foreground = try await verifiedContext(target)
        let mutation = call.name == "propose_command"
        if mutation || requireConfirmation {
            let args = try call.parameters()
            let alert = NSAlert(); alert.messageText = "确认在此机器执行命令"
            alert.informativeText = "连接入口：" + target.endpoint + "\n实际目标：" + foreground.username + "@" + foreground.hostname + "\n目录：" + directory + "\n\n" + String((args["purpose"] ?? call.name).prefix(1000))
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 570, height: 240))
            text.identifier = .init("Docklark.AI.Approval.Command"); text.setAccessibilityLabel("待确认的完整命令")
            text.isEditable = false; text.isRichText = false; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.string = args["command"] ?? command
            text.isVerticallyResizable = true; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
            let scroll = NSScrollView(frame: text.frame); scroll.documentView = text; scroll.hasVerticalScroller = true
            alert.accessoryView = scroll
            alert.addButton(withTitle: "执行此命令"); alert.addButton(withTitle: "拒绝")
            guard await approve(alert) else {
                try Task.checkCancellation()
                return AIToolRecord(name: call.name, command: args["command"] ?? command, directory: directory,
                    state: "已拒绝 · 未执行", output: "用户拒绝执行此命令。本轮已停止，不再请求确认或继续其他操作。", approvalDenied: true).recording(call)
            }
            // The user may navigate the terminal while the sheet is open.
            _ = try await verifiedContext(target)
        }
        try Task.checkCancellation(); _ = try session(target)
        let pinned = directory.isEmpty ? command : "cd " + ShellArgument.quote(directory) + " || exit 66\n" + command
        let display = mutation || call.name == "run_readonly_command" ? (try call.parameters())["command"] ?? command : command
        let startedAt = Date()
        let receipt = try await current.executeAICommand(pinned, generation: target.generation, timeout: mutation ? 90 : 30, allowsInteractiveInput: mutation, displayCommand: display)
        try Task.checkCancellation(); _ = try session(target)
        var record = AIToolRecord(name: call.name, command: display, directory: directory.isEmpty ? foreground.directory : directory,
            state: receipt.exitCode == 0 ? "完成 · exit 0 · 当前终端" : "失败 · exit \(receipt.exitCode) · 当前终端", output: receipt.output)
        record.actualTarget = foreground.username + "@" + foreground.hostname
        record.executedCommand = pinned; record.exitCode = receipt.exitCode
        record.startedAt = startedAt; record.finishedAt = Date(); record.outputTruncated = receipt.truncated
        return record.recording(call)
    }
    private func approve(_ alert: NSAlert) async -> Bool {
        guard let window = workspace?.window else { return false }
        let approval = AIRemoteApproval(alert: alert, parent: window)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                approval.continuation = continuation
                guard !Task.isCancelled else { approval.finish(false); return }
                alert.beginSheetModal(for: window) { response in approval.finish(response == .alertFirstButtonReturn) }
            }
        } onCancel: { Task { @MainActor in approval.cancel() } }
    }

}

@MainActor
private final class AIRemoteOperation {
    var cancel: (() -> Void)?
    var continuation: CheckedContinuation<Data, Error>?
    func finish(_ result: Result<Data, Error>) { let current = continuation; continuation = nil; current?.resume(with: result) }
}

@MainActor
private final class AIRemoteApproval {
    let alert: NSAlert
    weak var parent: NSWindow?
    var continuation: CheckedContinuation<Bool, Never>?
    init(alert: NSAlert, parent: NSWindow) { self.alert = alert; self.parent = parent }
    func finish(_ approved: Bool) { let current = continuation; continuation = nil; current?.resume(returning: approved) }
    func cancel() { if alert.window.sheetParent != nil { parent?.endSheet(alert.window, returnCode: .abort) }; alert.window.orderOut(nil); finish(false) }
}
