import Foundation

/// Catalog paths, not filesystem paths. A slash separates nested session folders.
public enum ConnectionFolder {
    public static func validate(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, path.utf8.count <= 256, parts.count <= 16,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
                  $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationError("目录使用 / 分隔，最多 16 层、256 字节；名称不能含空层、首尾空格、.、.. 或控制字符。")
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
    public var allConnectionFolders: [String] {
        Set((["默认"] + connectionFolders + connections.map(\.group)).flatMap(ConnectionFolder.ancestors))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    public mutating func addConnectionFolder(_ path: String) throws {
        try ConnectionFolder.validate(path)
        guard !allConnectionFolders.contains(path) else { throw ConfigurationError("同名目录已经存在。") }
        var next = self
        next.connectionFolders = Array(Set(connectionFolders + ConnectionFolder.ancestors(of: path))).sorted()
        try next.validate(); self = next
    }
    public mutating func renameConnectionFolder(_ path: String, to destination: String) throws {
        try ConnectionFolder.validate(destination)
        guard path != "默认", allConnectionFolders.contains(path) else { throw ConfigurationError("默认目录不能重命名，或原目录已经不存在。") }
        guard destination != path else { return }
        guard !ConnectionFolder.contains(destination, in: path) else { throw ConfigurationError("不能将目录移动到自己的子目录中。") }
        let previous = allConnectionFolders
        let descendants = previous.filter { ConnectionFolder.contains($0, in: path) }
        let targets = descendants.map { destination + $0.dropFirst(path.count) }
        guard Set(previous.filter { !descendants.contains($0) }).isDisjoint(with: targets) else {
            throw ConfigurationError("目标目录已经存在；为避免覆盖，不会自动合并目录。")
        }
        var next = self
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
        guard path != "默认", allConnectionFolders.contains(path) else { throw ConfigurationError("默认目录不能删除，或原目录已经不存在。") }
        var next = self
        next.connectionFolders.removeAll { ConnectionFolder.contains($0, in: path) }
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
    public init(catalog: Catalog, ids: Set<UUID>? = nil) {
        connections = catalog.connections.filter { ids == nil || ids!.contains($0.id) }.map {
            var copy = $0; copy.identityFile = ""; copy.authentication = .interactive; return copy
        }
        folders = ids == nil ? catalog.connectionFolders : []
        palettes = catalog.terminalPalettes
    }
    public func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 8 * 1024 * 1024 else { throw ConfigurationError("导出内容超过 8 MiB。") }
        return data
    }
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 8 * 1024 * 1024 else { throw ConfigurationError("导入文件不能超过 8 MiB。") }
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.format == "Docklark.connections", value.version == 1 else {
            throw ConfigurationError("不是受支持的 Docklark 连接配置；不支持直接导入 Xshell 专有配置。")
        }
        var check = Catalog(); check.connections = value.connections
        check.connectionFolders = value.folders; check.terminalPalettes = value.palettes
        try check.validate(); return value
    }
    public func appending(to catalog: Catalog) throws -> Catalog {
        var next = catalog
        next.connectionFolders = Array(Set(catalog.connectionFolders + folders)).sorted()
        var remapped: [String: String] = [:]
        for palette in palettes {
            if let existing = next.terminalPalettes.first(where: { $0.id == palette.id }) {
                if existing != palette {
                    let copy = palette.copied(name: palette.name + "（导入）")
                    remapped[palette.id] = copy.id; next.terminalPalettes.append(copy)
                }
            } else { next.terminalPalettes.append(palette) }
        }
        for profile in connections {
            var copy = profile; copy.id = UUID(); copy.modifiedAt = Date()
            // Do not trust authentication metadata or local paths in an imported file.
            copy.identityFile = ""; copy.authentication = .interactive
            if let id = copy.terminalPaletteID, let newID = remapped[id] { copy.terminalPaletteID = newID }
            next.connections.append(copy)
        }
        try next.validate(); return next
    }
}
