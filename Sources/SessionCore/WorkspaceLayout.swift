import Foundation

/// Runtime layout only. Session objects, credentials and AppKit never enter this tree.
public struct WorkspacePane: Codable, Equatable, Sendable {
    public let id: UUID
    public var tabs: [UUID]
    public var selected: UUID?
    public init(id: UUID = UUID(), tabs: [UUID] = [], selected: UUID? = nil) {
        self.id = id; self.tabs = tabs
        self.selected = selected.flatMap { tabs.contains($0) ? $0 : nil } ?? tabs.first
    }
}

public enum PaneEdge: String, CaseIterable, Sendable {
    case left, right, top, bottom
    public var horizontal: Bool { self == .left || self == .right }
    public var before: Bool { self == .left || self == .top }
    /// Coordinates start at the upper left, independent of the host view's orientation.
    public static func at(x: Double, y: Double, width: Double, height: Double) -> PaneEdge? {
        guard width > 0, height > 0, x >= 0, y >= 0, x <= width, y <= height else { return nil }
        let distances: [(PaneEdge, Double)] = [(.left, x / width), (.right, 1 - x / width),
                                             (.top, y / height), (.bottom, 1 - y / height)]
        return distances.filter { $0.1 <= 0.25 }.min { $0.1 < $1.1 }?.0
    }
}

public indirect enum WorkspaceNode: Codable, Equatable, Sendable {
    case pane(WorkspacePane)
    /// horizontal means side by side; first is left/top, second is right/bottom.
    case split(id: UUID, horizontal: Bool, ratio: Double, first: WorkspaceNode, second: WorkspaceNode)

    public var panes: [WorkspacePane] {
        switch self {
        case .pane(let pane): [pane]
        case .split(_, _, _, let first, let second): first.panes + second.panes
        }
    }
    public var minimumSize: (width: Double, height: Double) {
        minimumSize(paneMinimums: [:])
    }
    public func minimumSize(paneMinimums: [UUID: (width: Double, height: Double)]) -> (width: Double, height: Double) {
        switch self {
        case .pane(let pane): return paneMinimums[pane.id] ?? (WorkspaceSplitSizing.minimumWidth, WorkspaceSplitSizing.minimumHeight)
        case .split(_, let horizontal, _, let first, let second):
            let a = first.minimumSize(paneMinimums: paneMinimums), b = second.minimumSize(paneMinimums: paneMinimums)
            return horizontal ? (a.width + b.width + 1, max(a.height, b.height))
                              : (max(a.width, b.width), a.height + b.height + 1)
        }
    }
    fileprivate func replacing(_ id: UUID, with replacement: WorkspaceNode) -> WorkspaceNode {
        switch self {
        case .pane(let pane): pane.id == id ? replacement : self
        case .split(let key, let horizontal, let ratio, let first, let second):
            .split(id: key, horizontal: horizontal, ratio: ratio,
                   first: first.replacing(id, with: replacement), second: second.replacing(id, with: replacement))
        }
    }
    fileprivate func removing(_ tab: UUID) -> WorkspaceNode? {
        switch self {
        case .pane(var pane):
            guard let index = pane.tabs.firstIndex(of: tab) else { return self }
            pane.tabs.remove(at: index)
            guard !pane.tabs.isEmpty else { return nil }
            if pane.selected == tab { pane.selected = pane.tabs[min(index, pane.tabs.count - 1)] }
            return .pane(pane)
        case .split(let key, let horizontal, let ratio, let first, let second):
            let a = first.removing(tab), b = second.removing(tab)
            if let a, let b { return .split(id: key, horizontal: horizontal, ratio: ratio, first: a, second: b) }
            return a ?? b
        }
    }
    fileprivate func adjusting(_ id: UUID, ratio: Double) -> WorkspaceNode {
        guard case .split(let key, let horizontal, let old, let first, let second) = self else { return self }
        return .split(id: key, horizontal: horizontal, ratio: key == id ? min(0.99, max(0.01, ratio)) : old,
                      first: first.adjusting(id, ratio: ratio), second: second.adjusting(id, ratio: ratio))
    }
}

public enum WorkspaceArrangement: String, CaseIterable, Sendable {
    case columns, rows, grid, merged
    public var title: String { L10n.text("workspace.arrange." + rawValue) }
}

public struct WorkspaceLayout: Equatable, Sendable {
    public private(set) var root: WorkspaceNode
    public private(set) var activePane: UUID
    public init() {
        let pane = WorkspacePane(); root = .pane(pane); activePane = pane.id
    }
    public init(restoring root: WorkspaceNode, activePane: UUID) throws {
        let panes = root.panes, tabs = panes.flatMap(\.tabs)
        guard !panes.isEmpty, panes.count <= 64, tabs.count <= 256,
              Set(panes.map(\.id)).count == panes.count, Set(tabs).count == tabs.count,
              panes.contains(where: { $0.id == activePane }), root.validSnapshotDepth() else {
            throw ConfigurationError("无效工作区布局 / Invalid workspace layout")
        }
        self.root = root; self.activePane = activePane
    }
    public var panes: [WorkspacePane] { root.panes }
    public var tabs: [UUID] { panes.flatMap(\.tabs) }
    public func pane(_ id: UUID) -> WorkspacePane? { panes.first { $0.id == id } }
    public func containing(_ tab: UUID) -> WorkspacePane? { panes.first { $0.tabs.contains(tab) } }
    public mutating func activate(_ id: UUID) { if pane(id) != nil { activePane = id } }
    public mutating func select(_ tab: UUID) {
        guard var pane = containing(tab) else { return }
        pane.selected = tab; activePane = pane.id; root = root.replacing(pane.id, with: .pane(pane))
    }
    @discardableResult
    public mutating func insert(_ tab: UUID, in id: UUID, at index: Int? = nil, edge: PaneEdge? = nil) -> Bool {
        guard var pane = pane(id), !tabs.contains(tab) else { return false }
        if let edge {
            let new = WorkspacePane(tabs: [tab])
            root = root.replacing(id, with: .split(id: UUID(), horizontal: edge.horizontal, ratio: 0.5,
                first: .pane(edge.before ? new : pane), second: .pane(edge.before ? pane : new)))
            activePane = new.id
        } else {
            pane.tabs.insert(tab, at: min(max(0, index ?? pane.tabs.count), pane.tabs.count)); pane.selected = tab
            root = root.replacing(id, with: .pane(pane)); activePane = id
        }
        return true
    }
    public mutating func remove(_ tab: UUID) {
        root = root.removing(tab) ?? .pane(WorkspacePane(id: activePane))
        if pane(activePane) == nil { activePane = panes[0].id }
    }
    @discardableResult
    public mutating func move(_ tab: UUID, to destination: UUID, at index: Int? = nil, edge: PaneEdge? = nil) -> Bool {
        guard let source = containing(tab), var target = pane(destination) else { return false }
        if source.id == destination && edge == nil {
            let oldIndex = target.tabs.firstIndex(of: tab)!
            target.tabs.remove(at: oldIndex)
            let proposed = index ?? source.tabs.count
            let adjusted = proposed > oldIndex ? proposed - 1 : proposed
            target.tabs.insert(tab, at: min(max(0, adjusted), target.tabs.count)); target.selected = tab
            root = root.replacing(destination, with: .pane(target)); activePane = destination; return true
        }
        if source.id == destination && source.tabs.count == 1 { return false }
        var next = self; next.remove(tab)
        guard next.insert(tab, in: destination, at: index, edge: edge) else { return false }
        self = next; return true
    }
    public mutating func setRatio(_ ratio: Double, for split: UUID) {
        guard ratio.isFinite else { return }
        root = root.adjusting(split, ratio: ratio)
    }

    /// A one-shot reorder must retain the selected tab and reject missing/duplicate IDs.
    @discardableResult
    public mutating func reorder(_ ordered: [UUID], in id: UUID) -> Bool {
        guard var pane = pane(id), ordered.count == pane.tabs.count, Set(ordered) == Set(pane.tabs) else { return false }
        pane.tabs = ordered; root = root.replacing(id, with: .pane(pane)); return true
    }

    /// Rebuild only the split tree. Pane IDs, tabs, selection and active pane survive.
    @discardableResult
    public mutating func arrange(_ arrangement: WorkspaceArrangement, width: Double, height: Double,
                                 paneMinimums: [UUID: (width: Double, height: Double)] = [:]) -> Bool {
        guard panes.count > 1, width.isFinite, height.isFinite, width > 0, height > 0 else { return false }
        let groups = panes
        func joined(_ nodes: [WorkspaceNode], horizontal: Bool) -> WorkspaceNode {
            if nodes.count == 1 { return nodes[0] }
            let middle = nodes.count / 2
            return .split(id: UUID(), horizontal: horizontal, ratio: Double(middle) / Double(nodes.count),
                          first: joined(Array(nodes[..<middle]), horizontal: horizontal),
                          second: joined(Array(nodes[middle...]), horizontal: horizontal))
        }
        let next: WorkspaceNode
        switch arrangement {
        case .merged:
            next = .pane(WorkspacePane(id: activePane, tabs: tabs, selected: pane(activePane)?.selected))
        case .columns, .rows:
            next = joined(groups.map(WorkspaceNode.pane), horizontal: arrangement == .columns)
        case .grid:
            func grid(columns: Int) -> WorkspaceNode {
                var rows: [WorkspaceNode] = []
                for start in stride(from: 0, to: groups.count, by: columns) {
                    rows.append(joined(groups[start..<min(start + columns, groups.count)].map(WorkspaceNode.pane), horizontal: true))
                }
                return joined(rows, horizontal: false)
            }
            let columns = (1...groups.count).filter { columns in
                let minimum = grid(columns: columns).minimumSize(paneMinimums: paneMinimums)
                return minimum.width <= width && minimum.height <= height
            }.min { a, b in
                let ar = (groups.count + a - 1) / a, br = (groups.count + b - 1) / b
                let aScore = abs(a - ar), bScore = abs(b - br)
                return aScore == bScore ? a > b : aScore < bScore
            }
            guard let columns else { return false }
            next = grid(columns: columns)
        }
        let minimum = next.minimumSize(paneMinimums: paneMinimums)
        guard minimum.width <= width, minimum.height <= height else { return false }
        root = next; return true
    }
}

extension WorkspaceNode {
    fileprivate func validSnapshotDepth(_ depth: Int = 0) -> Bool {
        guard depth < 32 else { return false }
        switch self {
        case .pane(let pane): return pane.selected == nil || pane.tabs.contains(pane.selected!)
        case .split(_, _, let ratio, let first, let second):
            return ratio.isFinite && (0.01...0.99).contains(ratio) && first.validSnapshotDepth(depth + 1) && second.validSnapshotDepth(depth + 1)
        }
    }
}
