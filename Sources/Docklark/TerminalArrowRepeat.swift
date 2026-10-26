import AppKit

/// Samples the speed multiplier at each OS repeat, without a timer or catch-up queue.
struct TerminalArrowRepeat {
    static let maximumMultiplier = 16
    private(set) var keyCode: UInt16?
    private var startedAt: TimeInterval = 0
    private var lastTimestamp: TimeInterval = 0
    private var fraction: Double = 0

    mutating func reset() { self = Self() }

    mutating func count(keyCode: UInt16, timestamp: TimeInterval, isRepeat: Bool) -> Int {
        guard timestamp.isFinite else { reset(); return 1 }
        if !isRepeat || self.keyCode != keyCode || timestamp < lastTimestamp {
            self.keyCode = keyCode; startedAt = timestamp; fraction = 0
        }
        lastTimestamp = timestamp
        let extra = min(Double(Self.maximumMultiplier - 1), max(0, timestamp - startedAt - 1)) + fraction
        guard extra.isFinite, extra < Double(Int.max - 1) else { reset(); return 1 }
        let whole = Int(extra)
        fraction = extra - Double(whole)
        return min(Self.maximumMultiplier, 1 + whole)
    }
}

/// Own physical presses at the window, so repeats/releases cannot follow a new tab.
@MainActor
final class TerminalArrowKeyRouting {
    @MainActor
    private final class Press {
        weak var terminal: DocklarkTerminalView?
        let generation: UUID?
        var invalidated = false
        init(_ terminal: DocklarkTerminalView) {
            self.terminal = terminal; generation = terminal.inputTargetToken()
        }
    }
    private var presses: [UInt16: Press] = [:]
    private var acceleration = TerminalArrowRepeat()

    func owns(_ keyCode: UInt16) -> Bool { presses[keyCode] != nil }
    func resetAcceleration() { acceleration.reset() }
    func invalidate(for terminal: DocklarkTerminalView? = nil) {
        for (code, press) in presses where terminal == nil || press.terminal === terminal {
            press.invalidated = true
            if acceleration.keyCode == code { acceleration.reset() }
        }
    }

    private func isArrow(_ event: NSEvent) -> Bool {
        guard let characters = event.charactersIgnoringModifiers, characters.unicodeScalars.count == 1,
              let scalar = characters.unicodeScalars.first?.value else { return false }
        switch event.keyCode {
        case 123: return scalar == UInt32(NSLeftArrowFunctionKey)
        case 124: return scalar == UInt32(NSRightArrowFunctionKey)
        case 125: return scalar == UInt32(NSDownArrowFunctionKey)
        case 126: return scalar == UInt32(NSUpArrowFunctionKey)
        default: return false
        }
    }

    func keyDown(_ event: NSEvent, in window: DocklarkWindow, isKeyWindow: Bool) -> Bool {
        guard event.type == .keyDown else { return false }
        guard isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil else {
            invalidate(); return false
        }
        // Even modified repeats of an owned press must not cross a focus/generation boundary.
        if event.isARepeat, let press = presses[event.keyCode] {
            guard !press.invalidated, let terminal = press.terminal,
                  terminal.window === window, window.firstResponder === terminal,
                  terminal.inputTargetToken() == press.generation else {
                press.invalidated = true; acceleration.reset(); return true
            }
        }
        guard isArrow(event), let terminal = window.firstResponder as? DocklarkTerminalView,
              !terminal.hasMarkedText() else { acceleration.reset(); return false }
        if !event.isARepeat { presses[event.keyCode] = Press(terminal) }
        // Observe ownership but leave modified arrows on their ordinary AppKit/SwiftTerm route.
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            acceleration.reset(); return false
        }
        // A repeat arriving after focus moved into this window needs a fresh physical press.
        guard let press = presses[event.keyCode], !press.invalidated else { return true }
        let count = acceleration.count(keyCode: event.keyCode, timestamp: event.timestamp, isRepeat: event.isARepeat)
        // Preserve the physical press (and its Kitty release). Backpressure
        // limits repeats, never turns a later repeat into an orphan first event.
        let capacity = event.isARepeat ? max(0, terminal.repeatCapacity()) : 1
        for _ in 0..<min(count, capacity) {
            guard !press.invalidated, window.firstResponder === terminal, terminal.window === window,
                  terminal.inputTargetToken() == press.generation, !terminal.hasMarkedText(),
                  window.attachedSheet == nil, NSApp.modalWindow == nil else {
                press.invalidated = true; acceleration.reset(); break
            }
            // Extra sends only occur for an OS repeat, so Kitty receives repeatPress, not press.
            terminal.keyDown(with: event)
        }
        return true
    }

    func keyUp(_ event: NSEvent, in window: DocklarkWindow, isKeyWindow: Bool) -> Bool {
        guard event.type == .keyUp, let press = presses.removeValue(forKey: event.keyCode) else { return false }
        if acceleration.keyCode == event.keyCode { acceleration.reset() }
        // Fn may have changed this held arrow into navigation after the original press.
        if let terminal = press.terminal, terminal.navigationKeyPresses[event.keyCode] != nil { return false }
        if isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil,
           let terminal = press.terminal, terminal.window === window, terminal.inputTargetToken() == press.generation {
            terminal.keyUp(with: event)
        }
        return true
    }
}
