import AppKit
import SessionCore

@MainActor
final class SessionMoveCoordinator {
    static let shared = SessionMoveCoordinator()
    private let windows = NSHashTable<SessionWindowController>.weakObjects()
    private var preview: DropPreviewView?
    var registeredWorkspaces: [SessionWindowController] { windows.allObjects.filter(\.acceptsCommandRouting) }
    func register(_ controller: SessionWindowController) {
        windows.add(controller); NotificationCenter.default.post(name: WorkspaceCommandController.recipientsChanged, object: controller)
    }
    func unregister(_ controller: SessionWindowController) {
        windows.remove(controller); NotificationCenter.default.post(name: WorkspaceCommandController.recipientsChanged, object: controller)
    }
    struct Destination {
        let workspace: SessionWindowController
        let pane: SessionPaneController
        let index: Int?
        let edge: PaneEdge?
        let previewFrame: NSRect
    }
    func destination(at point: NSPoint) -> Destination? {
        // The gesture belongs to this application. Use its window order, including
        // non-workspace dialogs, rather than the desktop's unrelated foreground app.
        guard let window = NSApp.orderedWindows.first(where: {
            $0.isVisible && !$0.isMiniaturized && $0.frame.contains(point)
        }), let workspace = windows.allObjects.first(where: { $0.window === window }) else { return nil }
        let local = window.convertPoint(fromScreen: point)
        for pane in workspace.panes.values {
            let tabPoint = pane.tabBar.convert(local, from: nil)
            if !pane.tabBar.isHiddenOrHasHiddenAncestor, pane.tabBar.bounds.contains(tabPoint) {
                let rows = pane.tabButtons
                let rowPoint = pane.tabBar.row.convert(local, from: nil)
                let index = rows.firstIndex(where: { rowPoint.x < $0.frame.midX }) ?? rows.count
                let x = index < rows.count ? rows[index].frame.minX : (rows.last?.frame.maxX ?? 6)
                let rect = pane.view.convert(NSRect(x: x - 1, y: 2, width: 3, height: 28), from: pane.tabBar.row)
                return Destination(workspace: workspace, pane: pane, index: index, edge: nil, previewFrame: rect)
            }
            let terminal = pane.terminalContainer
            let position = terminal.convert(local, from: nil)
            guard terminal.bounds.contains(position) else { continue }
            let edge = PaneEdge.at(x: position.x, y: terminal.bounds.height - position.y,
                                   width: terminal.bounds.width, height: terminal.bounds.height)
            var rect = pane.view.convert(terminal.bounds, from: terminal)
            if let edge {
                if edge.horizontal {
                    rect.size.width /= 2; if edge == .right { rect.origin.x += rect.width }
                } else {
                    rect.size.height /= 2; if edge == .top { rect.origin.y += rect.height }
                }
            }
            return Destination(workspace: workspace, pane: pane, index: nil, edge: edge, previewFrame: rect)
        }
        return nil
    }
    func canDrop(_ id: UUID, from source: SessionWindowController, to destination: SessionWindowController,
                 pane: UUID, edge: PaneEdge?) -> Bool {
        guard source.canMove(id), destination.acceptsSessionMoves, destination.layout.pane(pane) != nil else { return false }
        if let edge {
            if source === destination, let origin = source.layout.containing(id), origin.id == pane, origin.tabs.count == 1 { return false }
            guard let view = destination.panes[pane]?.view else { return false }
            let current = destination.layout.pane(pane)
            let remainingID = source === destination && current?.selected == id
                ? current?.tabs.first(where: { $0 != id }) : current?.selected
            let a = destination.minimumPaneSize(for: remainingID.flatMap { destination.tab($0) })
            let b = destination.minimumPaneSize(for: source.tab(id))
            if edge.horizontal { return view.bounds.width >= a.width + b.width + 1 && view.bounds.height >= max(a.height, b.height) }
            return view.bounds.height >= a.height + b.height + 1 && view.bounds.width >= max(a.width, b.width)
        }
        return true
    }
    @discardableResult
    func move(_ id: UUID, from source: SessionWindowController, to target: SessionWindowController,
              pane: UUID, index: Int? = nil, edge: PaneEdge? = nil) -> Bool {
        guard canDrop(id, from: source, to: target, pane: pane, edge: edge), let entry = source.tab(id) else { return false }
        if source === target {
            var layout = source.layout
            guard layout.move(id, to: pane, at: index, edge: edge) else { return false }
            source.applyMovedLayout(layout); source.completeMove(closeIfEmpty: false)
        } else {
            var from = source.layout, to = target.layout
            guard to.insert(id, in: pane, at: index, edge: edge) else { return false }
            from.remove(id)
            // Commit on MainActor without yielding; callbacks are rebound before another event can run.
            source.applyMovedLayout(from, removing: id)
            target.applyMovedLayout(to, receiving: entry)
            target.completeMove(closeIfEmpty: false); source.completeMove(closeIfEmpty: true)
        }
        target.window?.makeKeyAndOrderFront(nil); return true
    }
    func updatePreview(_ id: UUID, from source: SessionWindowController, at point: NSPoint) {
        clearPreview()
        guard let destination = destination(at: point) else { return }
        let enabled = canDrop(id, from: source, to: destination.workspace, pane: destination.pane.id, edge: destination.edge)
        let view = DropPreviewView(frame: destination.previewFrame)
        view.allowed = enabled
        if destination.index == nil {
            view.caption = enabled ? destination.edge.map {
                switch $0 { case .left: L10n.text("session_move_coordinator.split_left"); case .right: L10n.text("session_move_coordinator.split_right"); case .top: L10n.text("session_move_coordinator.split_above"); case .bottom: L10n.text("session_move_coordinator.split_below") }
            } ?? L10n.text("session_move_coordinator.move_to_this_tab_group") : L10n.text("session_move_coordinator.cannot_split_or_move_here")
        }
        destination.pane.view.addSubview(view); preview = view
    }
    func clearPreview() { preview?.removeFromSuperview(); preview = nil }
    @discardableResult
    func finishDrag(_ id: UUID, from source: SessionWindowController, at point: NSPoint, cancelled: Bool) -> Bool {
        clearPreview()
        guard !cancelled, source.canMove(id) else { return false }
        if let destination = destination(at: point) {
            return move(id, from: source, to: destination.workspace, pane: destination.pane.id, index: destination.index, edge: destination.edge)
        }
        // Non-target chrome, sheets and obscured workspace areas cancel, rather than detach.
        if NSApp.windows.contains(where: { $0.isVisible && !$0.isMiniaturized && $0.frame.contains(point) }) { return false }
        guard let target = source.onCreateDetachedWindow?() else { return false }
        guard move(id, from: source, to: target, pane: target.layout.activePane) else { target.window?.close(); return false }
        if let window = target.window {
            let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
            let visible = screen?.visibleFrame ?? window.frame
            let size = NSSize(width: min(window.frame.width, visible.width), height: min(window.frame.height, visible.height))
            window.setFrame(NSRect(x: min(max(point.x - 80, visible.minX), visible.maxX - size.width),
                                   y: min(max(point.y - size.height + 20, visible.minY), visible.maxY - size.height),
                                   width: size.width, height: size.height), display: true)
        }
        return true
    }
}

@MainActor
private final class DropPreviewView: NSView {
    var allowed = true
    var caption = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor = allowed ? .controlAccentColor : .disabledControlTextColor
        color.withAlphaComponent(0.24).setFill(); bounds.fill()
        color.setStroke(); let border = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1)); border.lineWidth = 2; border.stroke()
        let text = NSAttributedString(string: caption, attributes: [.font: NSFont.systemFont(ofSize: 16, weight: .medium), .foregroundColor: NSColor.labelColor])
        let size = text.size(); text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}
