import Foundation

public struct WorkspaceTabSnapshot: Codable, Equatable, Sendable {
    public var id: UUID
    public var profileID: UUID?
    public var name: String
    public var color: UInt32?
    public var locked: Bool
    public init(id: UUID, profileID: UUID?, name: String, color: UInt32?, locked: Bool) {
        self.id = id; self.profileID = profileID; self.name = name; self.color = color; self.locked = locked
    }
}
public struct WorkspaceWindowSnapshot: Codable, Equatable, Sendable {
    public var root: WorkspaceNode
    public var activePane: UUID
    public var tabs: [WorkspaceTabSnapshot]
    public var frame: [Double]
    public var inspectorWidth: Double
    public var filesHeight: Double
    public var presentation: String
    public var sidebarVisible: Bool? = nil
    public var resourcesVisible: Bool? = nil
    public var filesVisible: Bool? = nil
    public var assistantVisible: Bool? = nil
    public var assistantWidth: Double? = nil
    public init(root: WorkspaceNode, activePane: UUID, tabs: [WorkspaceTabSnapshot], frame: [Double], inspectorWidth: Double, filesHeight: Double, presentation: String) {
        self.root = root; self.activePane = activePane; self.tabs = tabs; self.frame = frame
        self.inspectorWidth = inspectorWidth; self.filesHeight = filesHeight; self.presentation = presentation
    }
    public func validate() throws {
        let layout = try WorkspaceLayout(restoring: root, activePane: activePane)
        guard tabs.count <= 256, Set(tabs.map(\.id)) == Set(layout.tabs), Set(tabs.map(\.id)).count == tabs.count,
              frame.count == 4, frame.allSatisfy(\.isFinite), (200...20000).contains(frame[2]), (100...20000).contains(frame[3]),
              inspectorWidth.isFinite, filesHeight.isFinite,
              tabs.allSatisfy({ $0.name.utf8.count <= 1024 && ($0.color == nil || $0.color! <= 0xFFFFFF) }) else {
            throw ConfigurationError("无效工作区快照 / Invalid workspace snapshot")
        }
    }
}
public struct WorkspaceSnapshot: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var windows: [WorkspaceWindowSnapshot]
    public var date = Date()
    public init(name: String, windows: [WorkspaceWindowSnapshot]) { self.name = name; self.windows = windows }
    public func validate() throws {
        guard !name.isEmpty, name.utf8.count <= 256, windows.count <= 16 else { throw ConfigurationError("无效工作区 / Invalid workspace") }
        try windows.forEach { try $0.validate() }
    }
}

/// Applies only checked, non-credential fields and leaves runtime sessions untouched.
public struct ConnectionBatchChange: Sendable {
    public var group: String?
    public var favorite: Bool?
    public var paletteID: String?
    public var keepAliveInterval: Int?
    public var compression: Bool?
    public init() {}
    public func apply(to profile: inout ConnectionProfile) throws {
        if let group { try ConnectionFolder.validate(group); profile.group = group }
        if let favorite { profile.favorite = favorite }
        if let paletteID { profile.terminalPaletteID = paletteID.isEmpty ? nil : paletteID }
        if let keepAliveInterval { var options = profile.sshOptions ?? ConnectionOptions(); options.keepAliveInterval = keepAliveInterval; profile.sshOptions = options }
        if let compression { var options = profile.sshOptions ?? ConnectionOptions(); options.compression = compression; profile.sshOptions = options }
        try profile.validate()
    }
}
