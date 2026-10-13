import Foundation
import CSafeFiles
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum ConnectionKind: String, Codable, CaseIterable, Sendable {
    case direct, jumpServer
    public var title: String { self == .direct ? "直连 SSH" : "JumpServer SSH 入口" }
}

public enum TerminalColorScheme: String, Codable, CaseIterable, Sendable {
    case dark, light, system
    public var title: String {
        switch self { case .dark: "黑底"; case .light: "浅色"; case .system: "跟随界面" }
    }
}

public struct ConnectionProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: ConnectionKind
    public var host: String
    public var port: Int
    public var username: String
    public var identityFile: String
    public var group: String
    public var favorite: Bool
    // Optional for backward-compatible decoding of schema-1 catalogs.
    public var authentication: SSHAuthenticationMethod?
    /// Missing in schema-1 catalogs created before independent terminal colors.
    public var terminalColorScheme: TerminalColorScheme?
    public var terminalPaletteID: String?
    public var tabColorRGB: UInt32?
    public var notes: String?
    public var modifiedAt: Date?
    public var sshOptions: ConnectionOptions?
    public var authenticationMethod: SSHAuthenticationMethod {
        authentication ?? (identityFile.isEmpty ? .interactive : .privateKey)
    }
    public var credentialAccount: String {
        SSHCredentialKey.account(id: id, host: host, port: port, username: username)
    }
    public init(id: UUID = UUID(), name: String = "", kind: ConnectionKind = .jumpServer,
                host: String = "", port: Int = 22, username: String = "", identityFile: String = "",
                group: String = "默认", favorite: Bool = true, authentication: SSHAuthenticationMethod? = nil,
                terminalColorScheme: TerminalColorScheme? = nil, terminalPaletteID: String? = nil,
                tabColorRGB: UInt32? = nil, notes: String? = nil, modifiedAt: Date? = nil,
                sshOptions: ConnectionOptions? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.host = host; self.port = port
        self.username = username; self.identityFile = identityFile; self.group = group; self.favorite = favorite
        self.authentication = authentication
        self.terminalColorScheme = terminalColorScheme
        self.terminalPaletteID = terminalPaletteID; self.tabColorRGB = tabColorRGB
        self.notes = notes; self.modifiedAt = modifiedAt; self.sshOptions = sshOptions
    }
    public func configuration() throws -> SSHLaunchConfiguration {
        try SSHLaunchConfiguration(host: host, port: String(port), username: username,
                                   identityFile: identityFile, authentication: authenticationMethod, options: sshOptions ?? ConnectionOptions())
    }
    public func validate() throws {
        try validateLabel(name, field: "连接名称")
        try validateLabel(group, field: "分组")
        _ = try configuration()
        if let notes {
            guard notes.utf8.count <= 16384, !notes.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t"
            }) else { throw ConfigurationError("说明最多 16384 字节，不能包含隐藏控制字符。") }
        }
        if let tabColorRGB, tabColorRGB > 0xFFFFFF { throw ConfigurationError("选项卡颜色必须为有效的 RGB 颜色。") }
        if let terminalPaletteID {
            guard !terminalPaletteID.isEmpty, terminalPaletteID.utf8.count <= 128,
                  !terminalPaletteID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ConfigurationError("终端配色方案 ID 无效。")
            }
        }
    }
    public func matches(_ query: String) -> Bool {
        query.isEmpty || [name, group, host, username, kind.title, notes ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

public enum CommandMode: String, Codable, CaseIterable, Sendable {
    case preview, send, execute
    public var title: String {
        switch self { case .preview: "先预览"; case .send: "发送不回车"; case .execute: "发送并执行" }
    }
}
public struct QuickCommand: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var group: String
    public var text: String
    public var mode: CommandMode
    public var dangerous: Bool
    public init(id: UUID = UUID(), name: String = "", group: String = "常用", text: String = "",
                mode: CommandMode = .preview, dangerous: Bool = false) {
        self.id = id; self.name = name; self.group = group; self.text = text
        self.mode = mode; self.dangerous = dangerous
    }
    public func validate() throws {
        try validateLabel(name, field: "命令名称"); try validateLabel(group, field: "命令分组")
        guard !text.isEmpty, text.utf8.count <= 65536 else { throw ConfigurationError("命令内容必须为 1～65536 字节。") }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" })
        else { throw ConfigurationError("命令不能含有 ESC、NUL、回车或其他隐藏控制字符。") }
        if mode == .send && text.contains("\n") {
            throw ConfigurationError("“发送不回车”仅允许单行，避免换行使命令意外执行。")
        }
    }
}
private func validateLabel(_ value: String, field: String) throws {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.utf8.count <= 256,
          !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
        throw ConfigurationError("\(field)不能为空、超过 256 字节或包含控制字符。")
    }
}

public struct Catalog: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var connections: [ConnectionProfile] = []
    public var commands: [QuickCommand] = []
    public var terminalPalettes: [TerminalPalette] = []
    /// Explicit paths retain empty folders; legacy connection groups are also shown.
    public var connectionFolders: [String] = []
    public init() {}
    private enum CodingKeys: String, CodingKey { case schemaVersion, connections, commands, terminalPalettes, connectionFolders }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        connections = try values.decode([ConnectionProfile].self, forKey: .connections)
        commands = try values.decode([QuickCommand].self, forKey: .commands)
        connectionFolders = try values.decodeIfPresent([String].self, forKey: .connectionFolders) ?? []
        terminalPalettes = try values.decodeIfPresent([TerminalPalette].self, forKey: .terminalPalettes) ?? []
    }
    public func validate() throws {
        guard schemaVersion == 1 else { throw ConfigurationError("配置版本不受支持，请先备份，不要覆盖原文件。") }
        guard connections.count <= 10000, commands.count <= 10000 else { throw ConfigurationError("配置数量超过上限。") }
        guard Set(connections.map(\.id)).count == connections.count, Set(commands.map(\.id)).count == commands.count
        else { throw ConfigurationError("配置中存在重复 ID。") }
        try connections.forEach { try $0.validate() }; try commands.forEach { try $0.validate() }
        guard connectionFolders.count <= 10000, Set(connectionFolders).count == connectionFolders.count else {
            throw ConfigurationError("目录数量超过上限或存在重复目录。")
        }
        try connectionFolders.forEach { try ConnectionFolder.validate($0) }
        guard terminalPalettes.count <= 1000, Set(terminalPalettes.map(\.id)).count == terminalPalettes.count,
              terminalPalettes.allSatisfy({ $0.id.hasPrefix("custom.") }) else {
            throw ConfigurationError("自定义配色方案数量超限或存在无效、重复 ID。")
        }
        try terminalPalettes.forEach { try $0.validate() }
    }
    public static func moved<T>(_ values: [T], from index: Int, by delta: Int) -> [T] {
        var result = values
        let to = index + delta
        if result.indices.contains(index), result.indices.contains(to) { result.swapAt(index, to) }
        return result
    }
}

/// One application process owns this file. Corrupt/newer files are never silently replaced.
public final class CatalogFile {
    private static let maximumFileBytes = 8 * 1024 * 1024
    public let url: URL
    public init(url: URL) { self.url = url }
    public func load() throws -> Catalog {
        if !FileManager.default.fileExists(atPath: url.path) { return Catalog() }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Self.maximumFileBytes else { throw ConfigurationError("配置文件超过 8 MiB，请先检查文件。") }
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
        try catalog.validate(); return catalog
    }
    public func save(_ catalog: Catalog) throws {
        try catalog.validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(catalog)
        // A successful save must remain readable on the next launch. Check BEFORE replacing
        // the existing file, rather than discovering the size limit during the next load.
        guard data.count <= Self.maximumFileBytes else {
            throw ConfigurationError("配置保存后将超过 8 MiB，请减少命令数量或内容长度；原配置未修改。")
        }
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public enum CatalogLockError: LocalizedError, Equatable {
    case alreadyInUse
    case unavailable(Int32)
    public var errorDescription: String? {
        switch self {
        case .alreadyInUse: "另一份 Docklark 正在使用配置。请退出其他副本后重新打开；无需删除配置文件。"
        case .unavailable(let code): "无法锁定 Docklark 配置目录（系统错误 \(code)）。请检查目录权限，原配置未被覆盖。"
        }
    }
}

/// Prevent separate development app copies from overwriting one another's catalog.
public final class CatalogLock {
    private let fd: Int32
    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        fd = xs_catalog_lock(url.path)
        guard fd >= 0 else {
            let code = errno
            if code == EWOULDBLOCK || code == EAGAIN { throw CatalogLockError.alreadyInUse }
            throw CatalogLockError.unavailable(code)
        }
    }
    deinit { close(fd) }
}
