import AppKit
import SessionCore

/// Display metadata is projected onto the delivery plan; it never chooses recipients.
struct CommandTargetEntry: Equatable {
    let id: UUID
    let windowID: UUID?
    let windowTitle: String
    let name: String
    let endpoint: String
    let folder: String?
    let folderGroup: String
    let folderColor: UInt32?
    let isOrdinarySSH: Bool
    let canSend: Bool
    let unavailableReason: String?
    let isMissing: Bool
    var detail: String {
        [endpoint, folder.map(ConnectionFolder.displayPath), windowTitle,
         unavailableReason ?? toolText("可发送", "Ready")].compactMap { $0 }.joined(separator: " · ")
    }
    func matches(_ query: String) -> Bool {
        query.isEmpty || [name, endpoint, folder ?? "", windowTitle].contains { $0.localizedCaseInsensitiveContains(query) }
    }
    func missing() -> Self {
        Self(id: id, windowID: windowID, windowTitle: windowTitle, name: name, endpoint: endpoint,
             folder: folder, folderGroup: folderGroup, folderColor: folderColor, isOrdinarySSH: false,
             canSend: false, unavailableReason: toolText("会话已关闭或窗口不可用", "Session closed or window unavailable"), isMissing: true)
    }
}

struct CommandTargetPresentation: Equatable {
    struct Folder: Equatable {
        let path: String
        let color: UInt32?
        let count: Int
    }
    let sourceWindowID: UUID
    let sourceTitle: String
    let scope: CommandSendScope
    let entries: [CommandTargetEntry]
    let canSend: Bool
    var targetIDs: Set<UUID> { Set(entries.filter { !$0.isMissing }.map(\.id)) }
    var blockedCount: Int { entries.filter { !$0.canSend }.count }
    var windowCount: Int { Set(entries.compactMap(\.windowID)).count }
    var isBatch: Bool { scope != .activeSession }
    var folders: [Folder] {
        Dictionary(grouping: entries, by: \.folderGroup).map { path, values in
            Folder(path: path, color: values.first?.folderColor, count: values.count)
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
    var details: String { entries.map { $0.name + " · " + $0.detail }.joined(separator: "\n") }
}

struct CommandTargetHighlight: Equatable {
    var primarySource: String?
    var isBlocked = false
    var otherSources: [String] = []
    var isPrimary: Bool { primarySource != nil }
    var isTarget: Bool { isPrimary || !otherSources.isEmpty }
    var description: String {
        var parts: [String] = []
        if let primarySource {
            parts.append(toolText("发送目标 · ", "Send target · ") + primarySource)
            if isBlocked { parts.append(toolText("暂不可发送", "Not ready")) }
        }
        if !otherSources.isEmpty { parts.append(toolText("其他命令栏来源：", "Other composer sources: ") + otherSources.joined(separator: "、")) }
        return parts.joined(separator: "\n")
    }
}

@MainActor
enum CommandTargetHighlights {
    private(set) static weak var source: WorkspaceCommandController?
    static func activate(_ controller: WorkspaceCommandController) {
        source = controller; refresh()
    }
    static func remove(_ controller: WorkspaceCommandController) {
        if source === controller { source = nil }
        refresh()
    }
    static func presentation(for id: UUID) -> CommandTargetHighlight {
        var result = CommandTargetHighlight()
        // Ordinary active-session delivery needs no extra markers; explicit scopes do.
        if let source, let plan = source.targetPresentation, plan.isBatch || source.hasTemporaryScope,
           let entry = plan.entries.first(where: { $0.id == id && !$0.isMissing }) {
            result.primarySource = plan.sourceTitle; result.isBlocked = !entry.canSend
        }
        result.otherSources = SessionMoveCoordinator.shared.registeredWorkspaces.compactMap { workspace in
            guard workspace.commandController !== source, let plan = workspace.commandController.targetPresentation,
                  plan.isBatch || workspace.commandController.hasTemporaryScope, plan.targetIDs.contains(id) else { return nil }
            return plan.sourceTitle
        }.sorted()
        return result
    }
    static func refresh() {
        for workspace in SessionMoveCoordinator.shared.registeredWorkspaces {
            workspace.panes.values.forEach { $0.updateCommandTargets() }
        }
    }
}

/// An overlay that never intercepts terminal selection, input or drag gestures.
@MainActor
final class CommandTargetBorderView: NSView {
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError("Use init") }
    var highlight = CommandTargetHighlight() { didSet { isHidden = !highlight.isTarget; needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard highlight.isTarget else { return }
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        NSColor.windowBackgroundColor.setStroke(); path.lineWidth = 4; path.stroke()
        (highlight.isBlocked ? NSColor.systemOrange : NSColor.controlAccentColor).setStroke()
        path.lineWidth = highlight.isPrimary ? 2 : 1
        if !highlight.isPrimary { path.setLineDash([3, 3], count: 2, phase: 0) }
        path.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
