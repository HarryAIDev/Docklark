import Foundation

/// Catalog paths, not filesystem paths. A slash separates nested session folders.
public enum ConnectionFolder {
    /// The historical default path is a catalog identifier, not translated storage.
    public static func displayPath(_ path: String) -> String {
        guard path == "默认" || path.hasPrefix("默认/") else { return path }
        return L10n.text("folder.default") + path.dropFirst("默认".count)
    }
    public static func validate(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, path.utf8.count <= 256, parts.count <= 16,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
                  $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationError(L10n.text("connection_folders.separate_folders_with_paths_support_up_to_16_levels"))
        }
    }
    public static func contains(_ group: String, in folder: String) -> Bool {
        group == folder || group.hasPrefix(folder + "/")
    }
    public static func parent(of path: String) -> String? {
        guard let index = path.lastIndex(of: "/") else { return nil }
        return String(path[..<index])
    }
    public static func leaf(of path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }
    public static func ancestors(of path: String) -> [String] {
        var result = [path], next = parent(of: path)
        while let value = next { result.append(value); next = parent(of: value) }
        return result.reversed()
    }
}

extension Catalog {
    public func connectionFolderColor(for path: String) -> UInt32? {
        ConnectionFolder.ancestors(of: path).reversed().compactMap { connectionFolderColors[$0] }.first
    }
    public func tabColor(for profile: ConnectionProfile) -> UInt32? {
        profile.tabColorRGB ?? connectionFolderColor(for: profile.group)
    }
    public mutating func setConnectionFolderColor(_ color: UInt32?, for path: String) throws {
        try ConnectionFolder.validate(path)
        guard allConnectionFolders.contains(path), color.map({ $0 <= 0xFFFFFF }) ?? true else {
            throw ConfigurationError(L10n.text("connection_folders.invalid_colors"))
        }
        connectionFolderColors[path] = color
        if color != nil {
            connectionFolders = Array(Set(connectionFolders + ConnectionFolder.ancestors(of: path))).sorted()
        }
    }
    public var allConnectionFolders: [String] {
        Set((["默认"] + connectionFolders + connections.map(\.group)).flatMap(ConnectionFolder.ancestors))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    public mutating func addConnectionFolder(_ path: String) throws {
        try ConnectionFolder.validate(path)
        guard !allConnectionFolders.contains(path) else { throw ConfigurationError(L10n.text("connection_folders.a_folder_with_this_name_already_exists")) }
        var next = self
        next.connectionFolders = Array(Set(connectionFolders + ConnectionFolder.ancestors(of: path))).sorted()
        try next.validate(); self = next
    }
    public mutating func renameConnectionFolder(_ path: String, to destination: String) throws {
        try ConnectionFolder.validate(destination)
        guard path != "默认", allConnectionFolders.contains(path) else { throw ConfigurationError(L10n.text("connection_folders.the_default_folder_cannot_be_renamed_or_the_original")) }
        guard destination != path else { return }
        guard !ConnectionFolder.contains(destination, in: path) else { throw ConfigurationError(L10n.text("connection_folders.a_folder_cannot_be_moved_into_one_of_its")) }
        let previous = allConnectionFolders
        let descendants = previous.filter { ConnectionFolder.contains($0, in: path) }
        let targets = descendants.map { destination + $0.dropFirst(path.count) }
        guard Set(previous.filter { !descendants.contains($0) }).isDisjoint(with: targets) else {
            throw ConfigurationError(L10n.text("connection_folders.the_destination_folder_already_exists_folders_will_not_be"))
        }
        var next = self
        next.connectionFolderColors = Dictionary(uniqueKeysWithValues: connectionFolderColors.map { key, color in
            (ConnectionFolder.contains(key, in: path) ? destination + key.dropFirst(path.count) : key, color)
        })
        next.connectionFolders = Array(Set(connectionFolders.filter { !ConnectionFolder.contains($0, in: path) } +
            targets.flatMap(ConnectionFolder.ancestors))).sorted()
        for index in next.connections.indices where ConnectionFolder.contains(next.connections[index].group, in: path) {
            next.connections[index].group = destination + next.connections[index].group.dropFirst(path.count)
            next.connections[index].modifiedAt = Date()
        }
        try next.validate(); self = next
    }
    /// Removing a folder preserves its connections and moves them to the parent/default folder.
    public mutating func removeConnectionFolder(_ path: String) throws {
        guard path != "默认", allConnectionFolders.contains(path) else { throw ConfigurationError(L10n.text("connection_folders.the_default_folder_cannot_be_deleted_or_the_original")) }
        var next = self
        next.connectionFolders.removeAll { ConnectionFolder.contains($0, in: path) }
        next.connectionFolderColors = connectionFolderColors.filter { !ConnectionFolder.contains($0.key, in: path) }
        let destination = ConnectionFolder.parent(of: path) ?? "默认"
        for index in next.connections.indices where ConnectionFolder.contains(next.connections[index].group, in: path) {
            next.connections[index].group = destination; next.connections[index].modifiedAt = Date()
        }
        try next.validate(); self = next
    }
    public mutating func moveConnections(_ ids: Set<UUID>, to folder: String) throws {
        try ConnectionFolder.validate(folder)
        var next = self
        next.connectionFolders = Array(Set(connectionFolders + ConnectionFolder.ancestors(of: folder))).sorted()
        for index in next.connections.indices where ids.contains(next.connections[index].id) {
            next.connections[index].group = folder; next.connections[index].modifiedAt = Date()
        }
        try next.validate(); self = next
    }
}

/// Explicit portable export: authentication must be configured again after import.
/// No password, private-key bytes or machine-specific identity paths are included.
public struct ConnectionArchive: Codable, Sendable {
    public var format = "Docklark.connections"
    public var version = 1
    public var folders: [String]
    public var connections: [ConnectionProfile]
    public var palettes: [TerminalPalette]
    public var folderColors: [String: UInt32]
    private enum CodingKeys: String, CodingKey { case format, version, folders, connections, palettes, folderColors }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        version = try values.decode(Int.self, forKey: .version)
        folders = try values.decode([String].self, forKey: .folders)
        connections = try values.decode([ConnectionProfile].self, forKey: .connections)
        palettes = try values.decode([TerminalPalette].self, forKey: .palettes)
        folderColors = try values.decodeIfPresent([String: UInt32].self, forKey: .folderColors) ?? [:]
    }
    public init(catalog: Catalog, ids: Set<UUID>? = nil) {
        connections = catalog.connections.filter { ids == nil || ids!.contains($0.id) }.map {
            var copy = $0; copy.identityFile = ""; copy.managedKeyID = nil; copy.authentication = .interactive; return copy
        }
        folders = ids == nil ? catalog.connectionFolders : []
        let relevant = Set(connections.flatMap { ConnectionFolder.ancestors(of: $0.group) })
        folderColors = catalog.connectionFolderColors.filter { ids == nil || relevant.contains($0.key) }
        palettes = catalog.terminalPalettes
    }
    public func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 8 * 1024 * 1024 else { throw ConfigurationError(L10n.text("connection_folders.the_export_exceeds_8_mib")) }
        return data
    }
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 8 * 1024 * 1024 else { throw ConfigurationError(L10n.text("connection_folders.import_files_cannot_exceed_8_mib")) }
        let value = try JSONDecoder().decode(Self.self, from: data)
        try value.validate(); return value
    }
    public func validate() throws {
        guard format == "Docklark.connections", version == 1 else {
            throw ConfigurationError(L10n.text("connection_folders.unsupported_docklark_connection_archive_xshell_proprietary_files_cannot_be"))
        }
        var check = Catalog(); check.connections = connections
        check.connectionFolders = folders; check.terminalPalettes = palettes; check.connectionFolderColors = folderColors
        try check.validate()
    }
    public func appending(to catalog: Catalog) throws -> Catalog {
        try appendingWithIDMapping(to: catalog).catalog
    }
    public func appendingWithIDMapping(to catalog: Catalog) throws -> ConnectionImportResult {
        try validate()
        var next = catalog
        var ids: [UUID: UUID] = [:]
        var usedIDs = Set(catalog.connections.map(\.id)).union(connections.map(\.id))
        next.connectionFolders = Array(Set(catalog.connectionFolders + folders)).sorted()
        for (path, color) in folderColors where next.connectionFolderColors[path] == nil {
            next.connectionFolderColors[path] = color
        }
        var remapped: [String: String] = [:]
        for palette in palettes {
            if let existing = next.terminalPalettes.first(where: { $0.id == palette.id }) {
                if existing != palette {
                    let copy = palette.copied(name: palette.name + L10n.text("connection_folders.imported"))
                    remapped[palette.id] = copy.id; next.terminalPalettes.append(copy)
                }
            } else { next.terminalPalettes.append(palette) }
        }
        for profile in connections {
            var copy = profile
            repeat { copy.id = UUID() } while usedIDs.contains(copy.id)
            usedIDs.insert(copy.id); ids[profile.id] = copy.id; copy.modifiedAt = Date()
            // Do not trust authentication metadata or local paths in an imported file.
            copy.identityFile = ""; copy.managedKeyID = nil; copy.authentication = .interactive
            if let id = copy.terminalPaletteID, let newID = remapped[id] { copy.terminalPaletteID = newID }
            next.connections.append(copy)
        }
        // Archive IDs belong to the archive, never to an existing local connection.
        // Resolve after every new ID is known, so routes cannot bind to an unrelated local hop.
        for index in catalog.connections.count..<next.connections.count {
            if let hops = next.connections[index].workbench?.jumpHosts {
                next.connections[index].workbench?.jumpHosts = try hops.map { id in
                    guard let mapped = ids[id] else {
                        throw ConfigurationError("导入缺少跳板资料，请同时导出路径中的跳板连接 / Missing jump host; export the referenced jump connections together")
                    }
                    return mapped
                }
            }
        }
        try next.validate(); return ConnectionImportResult(catalog: next, connectionIDs: ids)
    }
}

public struct ConnectionImportResult: Sendable {
    public var catalog: Catalog
    public let connectionIDs: [UUID: UUID]
}
