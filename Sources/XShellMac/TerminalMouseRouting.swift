import AppKit

@MainActor
final class TerminalMousePress {
    enum Route { case remote, selection, menu, paste }
    let route: Route
    let generation: UUID?
    weak var window: NSWindow?
    init(route: Route, terminal: DocklarkTerminalView) {
        self.route = route; generation = terminal.inputTargetToken(); window = terminal.window
    }
}

extension DocklarkTerminalView {
    func cancelMouseGestures() { mousePresses.removeAll(); cancelMouseInteraction() }

    func routeMouseDown(_ event: NSEvent) {
        window?.makeFirstResponder(self)
        let route: TerminalMousePress.Route
        if reportsMouseInput(for: event) { route = .remote }
        else if event.buttonNumber == 1 || (event.buttonNumber == 0 && event.modifierFlags.contains(.control)) { route = .menu }
        else if event.buttonNumber == 2 { route = .paste }
        else { route = .selection }
        mousePresses[event.buttonNumber] = TerminalMousePress(route: route, terminal: self)
        switch route {
        case .menu: showContextMenu(event)
        case .paste: paste(self)
        case .remote, .selection: forwardOwnedMouseEvent(event, remote: route == .remote)
        }
    }

    func routeMouseContinuation(_ event: NSEvent, release: Bool) {
        guard let press = mousePresses[event.buttonNumber] else { return }
        if release { mousePresses.removeValue(forKey: event.buttonNumber) }
        guard press.generation == inputTargetToken(), press.window === window,
              window == nil || window?.firstResponder === self else { return }
        switch press.route {
        case .menu, .paste: return
        case .remote: forwardOwnedMouseEvent(event, remote: true)
        case .selection:
            forwardOwnedMouseEvent(event, remote: false)
            if release { copyUserSelection() }
        }
    }

    private func forwardOwnedMouseEvent(_ event: NSEvent, remote: Bool) {
        // A modifier change during a drag must not switch a local selection into
        // remote reports (or suppress a remote button's matching release).
        let previous = allowMouseReporting
        allowMouseReporting = remote && previous
        defer { allowMouseReporting = previous }
        if remote, event.modifierFlags.contains(.shift) {
            guard let copy = event.cgEvent?.copy() else { return }
            copy.flags.remove(.maskShift)
            guard let normalized = NSEvent(cgEvent: copy) else { return }
            forwardMouseEvent(normalized)
        } else { forwardMouseEvent(event) }
    }
}
