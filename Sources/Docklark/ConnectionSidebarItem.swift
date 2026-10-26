import AppKit
import SessionCore

/// Value snapshots avoid rebuilding the outline for unrelated monitor/status notifications.
struct ConnectionSidebarItem: Equatable {
    enum ID: Hashable {
        case openSessions, allConnections, folder(String), connection(UUID), session(UUID)
        var isContainer: Bool {
            switch self { case .openSessions, .allConnections, .folder: true; default: false }
        }
    }
    let id: ID
    let title: String
    var values: [String] = []
    var profileID: UUID?
    var color: UInt32?
    var state: TerminalSessionState?
    var children: [ConnectionSidebarItem] = []

    @MainActor
    static func roots(workspace: SessionWindowController, query: String, favorites: Bool) -> [Self] {
        let catalog = workspace.store.value
        let windows = SessionMoveCoordinator.shared.registeredWorkspaces.filter { $0.store === workspace.store }.sorted {
            if $0 === workspace { return true }; if $1 === workspace { return false }
            return $0.workspaceID.uuidString < $1.workspaceID.uuidString
        }
        let sessions = windows.flatMap(\.sessions).map { session($0, catalog: catalog) }.filter {
            query.isEmpty || ([$0.title] + $0.values).joined(separator: " ").localizedCaseInsensitiveContains(query)
        }
        let profiles = catalog.connections.filter { $0.matches(query) && (!favorites || $0.favorite) }
        let filtering = !query.isEmpty || favorites
        let matchingPaths = Set(profiles.flatMap { ConnectionFolder.ancestors(of: $0.group) })
        // Searching a folder also reveals matching empty folders.
        let paths = catalog.allConnectionFolders.filter {
            !filtering || matchingPaths.contains($0) || (!favorites && ConnectionFolder.displayPath($0).localizedCaseInsensitiveContains(query))
        }
        let visiblePaths = Set(paths.flatMap(ConnectionFolder.ancestors))
        let folders = catalog.allConnectionFolders.filter { visiblePaths.contains($0) }
        let byParent = Dictionary(grouping: folders, by: { ConnectionFolder.parent(of: $0) })
        let byFolder = Dictionary(grouping: profiles, by: \.group)
        func folder(_ path: String) -> Self {
            Self(id: .folder(path), title: path == "默认" ? ConnectionFolder.displayPath(path) : ConnectionFolder.leaf(of: path),
                 color: catalog.connectionFolderColor(for: path),
                 children: (byParent[path] ?? []).map(folder) + (byFolder[path] ?? []).map { profile($0, catalog: catalog) })
        }
        return [Self(id: .openSessions, title: toolText("已打开会话", "Open sessions"), children: sessions),
                Self(id: .allConnections, title: toolText("所有连接", "All connections"), children: (byParent[nil] ?? []).map(folder))]
    }

    @MainActor
    private static func profile(_ profile: ConnectionProfile, catalog: Catalog) -> Self {
        Self(id: .connection(profile.id), title: profile.name,
             values: [profile.name, profile.host, profile.username, "SSH", String(profile.port), profile.notes ?? ""],
             profileID: profile.id, color: catalog.tabColor(for: profile))
    }

    @MainActor
    static func session(_ session: SSHSession, catalog: Catalog) -> Self {
        let saved = catalog.connections.first { $0.id == session.profile.id }
        let local = session.state == .local || session.state == .localFailed
        let manual = session.lastManualInvocation
        let editable = manual == nil && !session.isAuxiliaryTool ? saved?.id : nil
        let host: String, user: String, port: String, transport: String
        if local {
            host = toolText("本地", "Local"); user = NSUserName(); port = "—"; transport = toolText("本地", "Local")
        } else if let manual {
            host = manual.resolvedHost ?? "—"; user = manual.resolvedUsername ?? "—"
            port = manual.resolvedPort.map(String.init) ?? "—"; transport = "SSH"
        } else {
            host = session.configuration.host; user = session.configuration.username
            port = String(session.configuration.port); transport = "SSH"
        }
        return Self(id: .session(session.id), title: session.displayName,
                    values: [session.displayName, host, user, transport, port,
                             editable != nil ? saved?.notes ?? "" : session.isAuxiliaryTool ? session.endpointLabel : ""],
                    profileID: editable, color: catalog.tabColor(for: saved ?? session.profile), state: session.state)
    }
}

@MainActor
final class ConnectionSidebarNode: NSObject {
    let item: ConnectionSidebarItem
    let children: [ConnectionSidebarNode]
    init(_ item: ConnectionSidebarItem) { self.item = item; children = item.children.map(ConnectionSidebarNode.init) }
}

@MainActor
final class ConnectionSidebarOutline: NSOutlineView {
    var openSelection: (() -> Void)?
    var contextMenu: ((Int) -> NSMenu)?
    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { openSelection?() }
        else { super.keyDown(with: event) }
    }
}

/// Manual outer layout keeps a long note or a short window from imposing a new window minimum.
@MainActor
final class ConnectionSidebarSurface: NSView {
    let search: NSSearchField, favorites: NSButton, tree: NSScrollView, details: NSScrollView, buttons: NSView
    override var isFlipped: Bool { true }
    init(search: NSSearchField, favorites: NSButton, tree: NSScrollView, details: NSScrollView, buttons: NSView) {
        self.search = search; self.favorites = favorites; self.tree = tree; self.details = details; self.buttons = buttons
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
        for child in [search, favorites, tree, details, buttons] { child.translatesAutoresizingMaskIntoConstraints = true; addSubview(child) }
        layout()
    }
    required init?(coder: NSCoder) { fatalError("Use init(search:favorites:tree:details:buttons:)") }
    override func layout() {
        super.layout()
        // A collapsed split item can temporarily be zero-sized; keep its internal layout intact.
        guard bounds.width >= 100, bounds.height >= 78 else { return }
        let width = max(0, bounds.width - 16), available = max(0, bounds.height - 78)
        let detailHeight = min(160, available * 0.45), treeHeight = available - detailHeight
        search.frame = NSRect(x: 8, y: 8, width: width - 32, height: 24)
        favorites.frame = NSRect(x: bounds.width - 36, y: 8, width: 28, height: 24)
        tree.frame = NSRect(x: 8, y: 38, width: width, height: treeHeight)
        details.frame = NSRect(x: 8, y: tree.frame.maxY + 6, width: width, height: detailHeight)
        buttons.frame = NSRect(x: 8, y: details.frame.maxY + 6, width: width, height: 24)
    }
}
