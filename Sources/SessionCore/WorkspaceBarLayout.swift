import Foundation

public enum WorkspaceBarID: String, Codable, CaseIterable, Sendable {
    case favorites, quickCommands
}

public enum WorkspaceBarEdge: String, Codable, CaseIterable, Sendable {
    case top, bottom, left, right
    public var isVertical: Bool { self == .left || self == .right }
}

/// Lists are in visual top-to-bottom order, including the two horizontal docks.
public struct WorkspaceBarLayout: Codable, Equatable, Sendable {
    public var top: [WorkspaceBarID] = [.favorites]
    public var bottom: [WorkspaceBarID] = [.quickCommands]
    public var left: [WorkspaceBarID] = []
    public var right: [WorkspaceBarID] = []
    public init() {}
    public subscript(edge: WorkspaceBarEdge) -> [WorkspaceBarID] {
        get {
            switch edge { case .top: top; case .bottom: bottom; case .left: left; case .right: right }
        }
        set {
            switch edge { case .top: top = newValue; case .bottom: bottom = newValue; case .left: left = newValue; case .right: right = newValue }
        }
    }
    public var isValid: Bool {
        let ids = WorkspaceBarEdge.allCases.flatMap { self[$0] }
        return ids.count == WorkspaceBarID.allCases.count && Set(ids) == Set(WorkspaceBarID.allCases)
    }
    public func edge(of bar: WorkspaceBarID) -> WorkspaceBarEdge {
        WorkspaceBarEdge.allCases.first { self[$0].contains(bar) } ?? (bar == .favorites ? .top : .bottom)
    }
    /// The insertion index refers to the destination with the moving bar removed.
    public mutating func move(_ bar: WorkspaceBarID, to edge: WorkspaceBarEdge, at index: Int) {
        for candidate in WorkspaceBarEdge.allCases { self[candidate].removeAll { $0 == bar } }
        self[edge].insert(bar, at: max(0, min(index, self[edge].count)))
    }
}

extension Catalog {
    public var orderedFavorites: [ConnectionProfile] {
        let favorites = connections.filter(\.favorite)
        let byID = Dictionary(uniqueKeysWithValues: favorites.map { ($0.id, $0) })
        var seen = Set<UUID>()
        return (favoriteOrder + favorites.map(\.id)).compactMap { id in
            guard let profile = byID[id], seen.insert(id).inserted else { return nil }
            return profile
        }
    }
    public mutating func retainFavoriteOrder() { favoriteOrder = orderedFavorites.map(\.id) }
    /// Invalid/stale snapshots are rejected before modifying the catalog.
    @discardableResult
    public mutating func reorderFavorites(_ ids: [UUID], expected: [UUID]) -> Bool {
        guard orderedFavorites.map(\.id) == expected, ids.count == expected.count,
              Set(ids) == Set(expected), Set(ids).count == ids.count else { return false }
        favoriteOrder = ids; return true
    }
    @discardableResult
    public mutating func reorderCommands(_ ids: [UUID], in group: String?, expected: [UUID]) -> Bool {
        let slots = commands.indices.filter { group == nil || commands[$0].group == group }
        let old = slots.map { commands[$0] }
        guard old.map(\.id) == expected, ids.count == expected.count,
              Set(ids) == Set(expected), Set(ids).count == ids.count else { return false }
        let byID = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        for (slot, id) in zip(slots, ids) { commands[slot] = byID[id]! }
        return true
    }
    /// Insertion index is measured before removing the dragged item.
    public static func inserting(_ id: UUID, in ids: [UUID], at index: Int) -> [UUID] {
        guard let origin = ids.firstIndex(of: id) else { return ids }
        var result = ids; result.remove(at: origin)
        let insertion = max(0, min(ids.count, index))
        result.insert(id, at: max(0, min(result.count, insertion - (origin < insertion ? 1 : 0))))
        return result
    }
}
