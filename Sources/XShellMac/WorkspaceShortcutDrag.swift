import AppKit
import SessionCore

/// App-local gestures follow the tab drag model. Command text never enters a pasteboard.
@MainActor
final class WorkspaceShortcutDrag {
    enum Payload {
        case bar(WorkspaceBarID)
        case favorite(UUID)
        case command(QuickCommand, group: String?)
        var barID: WorkspaceBarID {
            switch self { case .bar(let id): id; case .favorite: .favorites; case .command: .quickCommands }
        }
        var itemID: UUID? {
            switch self { case .bar: nil; case .favorite(let id): id; case .command(let command, _): command.id }
        }
    }
    private let workspace: SessionWindowController
    private let payload: Payload
    private let expectedIDs: [UUID]
    private let originalLayout: WorkspaceBarLayout
    private var preview: ShortcutDropPreview?
    private var lastScroll = -Double.infinity
    private var hoveredPane: UUID?
    private var hoveredWindow: UUID?
    private var capturedTarget: WorkspaceCommandController.DropTarget?
    private enum Destination {
        case reorder(Int)
        case dock(WorkspaceDockHost.Destination)
        case terminal(SessionWindowController, WorkspaceCommandController.DropTarget)
    }
    private var destination: Destination?
    init(workspace: SessionWindowController, payload: Payload) {
        self.workspace = workspace; self.payload = payload; originalLayout = workspace.viewPreferences.barLayout
        switch payload {
        case .bar: expectedIDs = []
        case .favorite: expectedIDs = workspace.store.value.orderedFavorites.map(\.id)
        case .command(_, let group): expectedIDs = workspace.store.value.commands.filter { group == nil || $0.group == group }.map(\.id)
        }
    }
    var sourceIsCurrent: Bool {
        guard workspace.acceptsCommandRouting, workspace.window?.isVisible == true, workspace.window?.attachedSheet == nil,
              NSApp.modalWindow == nil, workspace.viewPreferences.barLayout == originalLayout,
              workspace.viewPreferences.isVisible(WorkspaceRow(rawValue: payload.barID.rawValue)!) else { return false }
        switch payload {
        case .bar: return true
        case .favorite(let id): return expectedIDs.contains(id) && workspace.store.value.orderedFavorites.map(\.id) == expectedIDs
        case .command(let command, let group):
            return workspace.commandController.selectedCommandGroup == group &&
                workspace.store.value.commands.first { $0.id == command.id } == command &&
                workspace.store.value.commands.filter { group == nil || $0.group == group }.map(\.id) == expectedIDs
        }
    }
    func track(_ event: NSEvent, button: ActionButton, click: () -> Void) {
        guard let window = button.window else { return }
        let origin = window.convertPoint(toScreen: event.locationInWindow)
        var point = origin, dragging = false
        button.highlight(true)
        defer { clearPreview(); button.highlight(false); if dragging { NSCursor.pop() }; sourceBar?.list.reconcileButtonHover() }
        while true {
            guard sourceIsCurrent, button.window === window, !button.isHiddenOrHasHiddenAncestor else { return }
            guard let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
                until: Date(timeIntervalSinceNow: 0.05), inMode: .eventTracking, dequeue: true) else {
                if dragging { update(at: point) }; continue
            }
            if next.type == .keyDown { if next.keyCode == 53 { return }; continue }
            point = window.convertPoint(toScreen: next.locationInWindow)
            if next.type == .leftMouseDragged {
                if !dragging, hypot(point.x - origin.x, point.y - origin.y) >= 5 {
                    dragging = true; button.highlight(false); button.hoverFeedback.setHovered(false, animated: false); NSCursor.closedHand.push()
                }
                if dragging { update(at: point) }
                else { button.highlight(button.visibleRect.contains(button.convert(next.locationInWindow, from: nil))) }
            } else {
                if dragging { update(at: point); _ = finish() }
                else if button.visibleRect.contains(button.convert(next.locationInWindow, from: nil)) { click() }
                return
            }
        }
    }
    private var sourceBar: WorkspaceShortcutBar? { workspace.shortcutDock?.bars[payload.barID] }
    private func frontWindow(at point: NSPoint) -> NSWindow? {
        NSApp.orderedWindows.first { $0.isVisible && !$0.isMiniaturized && $0.frame.contains(point) }
    }
    func update(at point: NSPoint) {
        clearPreview(); destination = nil
        guard sourceIsCurrent, let window = frontWindow(at: point) else { resetTerminalTarget(); return }
        let local = window.convertPoint(fromScreen: point)
        if case .bar(let id) = payload {
            guard window === workspace.window, let dock = workspace.shortcutDock,
                  let target = dock.destination(at: dock.convert(local, from: nil), moving: id) else { return }
            destination = .dock(target)
            showPreview(in: dock, frame: target.frame, caption: L10n.text("shortcut_drag.dock." + target.edge.rawValue)); return
        }
        if window === workspace.window, let bar = sourceBar, !bar.isHiddenOrHasHiddenAncestor,
           bar.list.visibleRect.contains(bar.list.convert(local, from: nil)) {
            resetTerminalTarget()
            guard workspace.store.loadError == nil, !workspace.store.isSavingCredentials else { return }
            autoscroll(bar.list, at: bar.list.convert(local, from: nil))
            let placement = insertion(in: bar.list, at: bar.list.row.convert(local, from: nil))
            destination = .reorder(placement.index)
            showPreview(in: bar.list, frame: bar.list.convert(placement.frame, from: bar.list.row).intersection(bar.list.bounds)); return
        }
        guard case .command(let command, _) = payload,
              let targetWindow = SessionMoveCoordinator.shared.registeredWorkspaces.first(where: { $0.window === window }),
              let pane = targetWindow.panes.values.first(where: {
                  !$0.terminalContainer.isHiddenOrHasHiddenAncestor && $0.terminalContainer.visibleRect.contains($0.terminalContainer.convert(local, from: nil))
              }) else { resetTerminalTarget(); return }
        // Keep the first target for this hovered pane even if a new tab/session appears there.
        if hoveredPane != pane.id || hoveredWindow != targetWindow.workspaceID {
            hoveredPane = pane.id; hoveredWindow = targetWindow.workspaceID
            capturedTarget = targetWindow.commandController.dropTarget(in: pane.id)
        }
        let allowed = capturedTarget.flatMap { targetWindow.commandController.sessionForDrop($0) } != nil
        if let target = capturedTarget, allowed { destination = .terminal(targetWindow, target) }
        showPreview(in: pane.terminalContainer, frame: pane.terminalContainer.bounds,
            caption: L10n.text(allowed ? (command.text.contains("\n") ? "shortcut_drag.stage" : "shortcut_drag.insert") : "shortcut_drag.unavailable"), allowed: allowed)
    }
    private func resetTerminalTarget() { hoveredPane = nil; hoveredWindow = nil; capturedTarget = nil }
    @discardableResult
    func finish(cancelled: Bool = false) -> Bool {
        clearPreview()
        guard !cancelled, sourceIsCurrent, let destination else { return false }
        switch destination {
        case .dock(let target):
            var layout = originalLayout; layout.move(payload.barID, to: target.edge, at: target.index)
            workspace.viewPreferences.setBarLayout(layout); return true
        case .reorder(let index):
            guard let id = payload.itemID else { return false }
            let ids = Catalog.inserting(id, in: expectedIDs, at: index)
            if ids == expectedIDs { return true }
            return workspace.store.modify { catalog in
                let changed: Bool
                switch payload {
                case .favorite: changed = catalog.reorderFavorites(ids, expected: expectedIDs)
                case .command(_, let group): changed = catalog.reorderCommands(ids, in: group, expected: expectedIDs)
                case .bar: changed = false
                }
                guard changed else { throw ConfigurationError(L10n.text("shortcut_drag.changed")) }
            }
        case .terminal(let targetWindow, let target):
            guard case .command(let command, _) = payload else { return false }
            return targetWindow.commandController.insertDroppedCommand(command, target: target, sourceIsCurrent: { self.sourceIsCurrent })
        }
    }
    private func insertion(in list: HorizontalBar, at point: NSPoint) -> (index: Int, frame: NSRect) {
        let items = list.row.arrangedSubviews.compactMap { $0 as? ActionButton }.filter { $0.shortcutID != nil }
        let index = items.firstIndex { item in
            list.isVertical ? (list.row.isFlipped ? point.y < item.frame.midY : point.y > item.frame.midY) : point.x < item.frame.midX
        } ?? items.count
        if list.isVertical {
            let y: CGFloat
            if index < items.count { y = list.row.isFlipped ? items[index].frame.minY : items[index].frame.maxY }
            else { y = list.row.isFlipped ? (items.last?.frame.maxY ?? 2) : (items.last?.frame.minY ?? 2) }
            return (index, NSRect(x: 6, y: y - 1, width: max(0, list.row.bounds.width - 12), height: 3))
        }
        let x = index < items.count ? items[index].frame.minX : (items.last?.frame.maxX ?? 6)
        return (index, NSRect(x: x - 1, y: 2, width: 3, height: max(0, list.bounds.height - 4)))
    }
    private func autoscroll(_ list: HorizontalBar, at point: NSPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastScroll >= 0.04 else { return }
        lastScroll = now
        let edge: CGFloat = 22, step: CGFloat = 12
        if list.isVertical {
            let down = list.isFlipped ? point.y : list.bounds.height - point.y
            let visualDelta: CGFloat = down < edge ? -step : (down > list.bounds.height - edge ? step : 0)
            let delta = list.row.isFlipped ? visualDelta : -visualDelta
            let limit = max(0, list.row.bounds.height - list.contentView.bounds.height)
            let y = min(limit, max(0, list.contentView.bounds.minY + delta))
            if y != list.contentView.bounds.minY {
                list.contentView.scroll(to: NSPoint(x: 0, y: y)); list.reflectScrolledClipView(list.contentView)
            }
            list.reconcileButtonHover()
        } else { list.scrollHorizontally(by: point.x < edge ? -step : (point.x > list.bounds.width - edge ? step : 0)) }
    }
    private func clearPreview() { preview?.removeFromSuperview(); preview = nil }
    private func showPreview(in view: NSView, frame: NSRect, caption: String = "", allowed: Bool = true) {
        guard !frame.isEmpty else { return }
        let overlay = ShortcutDropPreview(frame: frame); overlay.caption = caption; overlay.allowed = allowed
        view.addSubview(overlay); preview = overlay
    }
}

@MainActor
private final class ShortcutDropPreview: NSView {
    var caption = ""
    var allowed = true
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor = allowed ? .controlAccentColor : .disabledControlTextColor
        color.withAlphaComponent(caption.isEmpty ? 1 : 0.16).setFill(); bounds.fill()
        guard !caption.isEmpty else { return }
        color.setStroke(); let border = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1)); border.lineWidth = 2; border.stroke()
        let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byWordWrapping
        let text = NSAttributedString(string: caption, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
        let rect = bounds.insetBy(dx: 4, dy: 2)
        let height = text.boundingRect(with: rect.size, options: [.usesLineFragmentOrigin]).height
        text.draw(with: NSRect(x: rect.minX, y: rect.midY - min(height, rect.height) / 2, width: rect.width, height: min(height, rect.height)), options: [.usesLineFragmentOrigin])
    }
}
