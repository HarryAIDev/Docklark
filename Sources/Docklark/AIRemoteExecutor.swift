import AppKit
import SessionCore

@MainActor
final class AIRemoteExecutor {
    weak var workspace: SessionWindowController?
    init(workspace: SessionWindowController) { self.workspace = workspace }
    private func session(_ target: AITerminalTarget) throws -> SSHSession {
        guard let workspace, workspace.workspaceID == target.workspaceID,
              let session = workspace.session(target.sessionID), session.inputGeneration == target.generation, session.canOpenSFTP else {
            throw AIError.toolDenied("目标会话已断开或发生变化；请重新选择查询范围。")
        }
        return session
    }
    func resolveDirectory(_ target: AITerminalTarget) async throws -> AITerminalContext {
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
    func execute(_ call: AIToolCall, target: AITerminalTarget, directory: String, requireConfirmation: Bool = false) async throws -> AIToolRecord {
        let current = try session(target)
        let command = try AIToolPolicy.command(for: call, root: directory)
        let mutation = call.name == "propose_command"
        if mutation || requireConfirmation {
            let args = try call.parameters()
            let alert = NSAlert(); alert.messageText = "确认在此机器执行命令"
            alert.informativeText = target.endpoint + "\n目录：" + directory + "\n\n" + String((args["purpose"] ?? call.name).prefix(1000))
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 570, height: 240))
            text.identifier = .init("Docklark.AI.Approval.Command"); text.setAccessibilityLabel("待确认的完整命令")
            text.isEditable = false; text.isRichText = false; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.string = args["command"] ?? command
            text.isVerticallyResizable = true; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
            let scroll = NSScrollView(frame: text.frame); scroll.documentView = text; scroll.hasVerticalScroller = true
            alert.accessoryView = scroll
            alert.addButton(withTitle: "执行此命令"); alert.addButton(withTitle: "拒绝")
            guard await approve(alert) else {
                try Task.checkCancellation()
                return AIToolRecord(name: call.name, command: args["command"] ?? "", directory: directory,
                    state: "已拒绝 · 未执行", output: "用户拒绝执行此命令。本轮已停止，不再请求确认或继续其他操作。", approvalDenied: true)
            }
        }
        try Task.checkCancellation(); _ = try session(target)
        let foreground = try await resolveDirectory(target)
        guard foreground.acceptsCommands == true, ["bash", "zsh", "sh", "dash", "ksh"].contains(foreground.process) else {
            throw AIError.toolDenied("当前终端正在运行 " + foreground.process + "。请回到空闲的 Bash、Zsh 或兼容 sh 的提示符后再执行 AI 命令。")
        }
        _ = try session(target)
        let pinned = directory.isEmpty ? command : "cd " + ShellArgument.quote(directory) + " || exit 66\n" + command
        let display = mutation || call.name == "run_readonly_command" ? (try call.parameters())["command"] ?? command : command
        let receipt = try await current.executeAICommand(pinned, generation: target.generation, timeout: mutation ? 90 : 30, allowsInteractiveInput: mutation, displayCommand: display)
        try Task.checkCancellation(); _ = try session(target)
        return AIToolRecord(name: call.name, command: display, directory: directory.isEmpty ? foreground.directory : directory,
            state: receipt.exitCode == 0 ? "完成 · exit 0 · 当前终端" : "失败 · exit \(receipt.exitCode) · 当前终端", output: receipt.output)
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
