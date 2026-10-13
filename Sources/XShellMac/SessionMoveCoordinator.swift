import AppKit
import SessionCore

@MainActor
final class SessionTabButton: NSButton {
    let sessionID: UUID
    weak var pane: SessionPaneController?
    init(tab: WorkspaceTabContent, index: Int, selected: Bool, pane: SessionPaneController) {
        sessionID = tab.id; self.pane = pane
        super.init(frame: .zero)
        title = "\(tab.session?.isRunning == true ? "●" : "○") \(index + 1) \(tab.session?.displayName ?? "新标签")"
        font = .systemFont(ofSize: 12); bezelStyle = .rounded; setButtonType(.toggle)
        state = selected ? .on : .off; target = self; action = #selector(selectTab)
        let text = NSMutableAttributedString(string: title, attributes: [.font: font!, .foregroundColor: NSColor.labelColor])
        text.addAttribute(.foregroundColor, value: selected ? NSColor.systemGreen : NSColor.secondaryLabelColor, range: NSRange(location: 0, length: 1))
        attributedTitle = text; attributedAlternateTitle = text
        toolTip = "\(tab.session?.configuration.endpointLabel ?? "快速连接")\n拖动标签可排序、分屏或移到独立窗口。\n标签 ID：\(tab.id)"
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    @objc private func selectTab() { pane?.workspace?.select(sessionID) }
    override func mouseDown(with event: NSEvent) {
        guard let source = pane?.workspace, let window else { return }
        let origin = window.convertPoint(toScreen: event.locationInWindow)
        var dragging = false
        let coordinator = SessionMoveCoordinator.shared
        defer { coordinator.clearPreview(); if dragging { NSCursor.pop() } }
        // Native tracking keeps mouse-up and Escape distinguishable; an unaccepted drop is
        // never mistaken for a request to detach. No pasteboard or global event hook is used.
        while true {
            guard let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
                                              until: Date(timeIntervalSinceNow: 0.1), inMode: .eventTracking, dequeue: true) else {
                // Track the delivered gesture rather than global hardware button state;
                // accessibility/remote-control input can have no physical button pressed.
                if source.window?.isVisible != true { return }
                continue
            }
            if next.type == .keyDown {
                if next.keyCode == 53 { return }
                continue
            }
            let point = window.convertPoint(toScreen: next.locationInWindow)
            if next.type == .leftMouseDragged {
                if !dragging, hypot(point.x - origin.x, point.y - origin.y) >= 5 {
                    guard source.canMove(sessionID) else { return }
                    dragging = true; NSCursor.closedHand.push()
                }
                if dragging { coordinator.updatePreview(sessionID, from: source, at: point) }
            } else {
                if dragging { coordinator.finishDrag(sessionID, from: source, at: point, cancelled: false) }
                else { selectTab() }
                return
            }
        }
    }
}

@MainActor
final class SessionMoveCoordinator {
    static let shared = SessionMoveCoordinator()
    private let windows = NSHashTable<SessionWindowController>.weakObjects()
    private var preview: DropPreviewView?
    func register(_ controller: SessionWindowController) { windows.add(controller) }
    func unregister(_ controller: SessionWindowController) { windows.remove(controller) }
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
            if pane.tabBar.bounds.contains(tabPoint) {
                let rows = pane.tabButtons.compactMap(\.superview)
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
            if edge.horizontal { return view.bounds.width >= 841 && view.bounds.height >= 340 }
            return view.bounds.height >= 681 && view.bounds.width >= 420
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
                switch $0 { case .left: "左侧分屏"; case .right: "右侧分屏"; case .top: "上方分屏"; case .bottom: "下方分屏" }
            } ?? "加入此标签组" : "无法在此分屏或移动"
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
