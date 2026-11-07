import AppKit
import SessionCore

@MainActor
extension SSHSession {
    func readAIContextFromTerminal(generation: UUID) async throws -> AITerminalContext {
        let result = try await executeAICommand(AITerminalContext.foregroundCommand, generation: generation, timeout: 8, displayCommand: "pwd -P; hostname; id -un; ps -p $$ -o comm=; tty")
        return try AITerminalContext.decodeForeground(result)
    }
}

@MainActor
final class AITerminalOperation {
    let id: UUID
    let generation: UUID
    let allowsInteractiveInput: Bool
    var capture = AITerminalCapture()
    var timer: Timer?
    var completion: ((Result<AITerminalResult, Error>) -> Void)?
    let displayCommand: String
    init(id: UUID, generation: UUID, allowsInteractiveInput: Bool, displayCommand: String) { self.id = id; self.generation = generation; self.allowsInteractiveInput = allowsInteractiveInput; self.displayCommand = displayCommand }
    func finish(_ result: Result<AITerminalResult, Error>) {
        timer?.invalidate(); timer = nil
        let callback = completion; completion = nil; callback?(result)
    }
}
