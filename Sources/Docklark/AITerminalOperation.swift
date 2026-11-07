import AppKit
import SessionCore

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
