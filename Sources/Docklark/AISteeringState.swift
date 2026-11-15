import Foundation
import SessionCore

@MainActor
final class AISteeringState {
    enum Phase { case preparing, generating, tool }
    let target: AITerminalTarget?
    var phase = Phase.preparing
    var pending: [UUID] = []
    var sentNative: [UUID] = []
    var sending: [UUID] = []
    var secrets: [String] = []
    var generation: Task<Void, Error>?
    var generationID = UUID()
    var nativeTask: Task<Void, Never>?
    var codex: CodexAgentRun?
    var responses: AIResponsesWebSocket?
    var fallback = false
    var steeringUncertain = false
    var calls = 0
    var writes = Set<String>()
    init(target: AITerminalTarget?) { self.target = target }
    func cancel() {
        generation?.cancel(); nativeTask?.cancel(); responses?.close()
    }
}
