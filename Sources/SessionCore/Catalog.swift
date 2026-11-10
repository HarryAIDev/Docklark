import Foundation
import CSafeFiles
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum ConnectionKind: String, Codable, CaseIterable, Sendable {
    case direct, jumpServer
    public var title: String { self == .direct ? L10n.text("catalog.direct_ssh") : L10n.text("catalog.jumpserver_ssh_gateway") }
}

public enum TerminalColorScheme: String, Codable, CaseIterable, Sendable {
    case dark, light, system
    public var title: String {
        switch self { case .dark: L10n.text("catalog.dark"); case .light: L10n.text("common.light"); case .system: L10n.text("common.match_appearance") }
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
    public var managedKeyID: UUID? = nil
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
    public var workbench: ConnectionWorkbenchSettings? = nil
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
        try validateLabel(name, field: L10n.text("catalog.connection_name"))
        try validateLabel(group, field: L10n.text("common.group"))
        _ = try configuration()
        if let workbench {
            let hops = workbench.jumpHosts ?? []
            guard hops.count <= 7, Set(hops).count == hops.count, !hops.contains(id) else { throw ConfigurationError("无效跳板列表 / Invalid jump host list") }
            if let group = workbench.commandGroup { try CommandGroup.validate(group) }
        }
        if let notes {
            guard notes.utf8.count <= 16384, !notes.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t"
            }) else { throw ConfigurationError(L10n.text("catalog.notes_cannot_exceed_16384_bytes_or_contain_hidden_control")) }
        }
        if let tabColorRGB, tabColorRGB > 0xFFFFFF { throw ConfigurationError(L10n.text("catalog.tab_color_must_be_a_valid_rgb_color")) }
        if let terminalPaletteID {
            guard !terminalPaletteID.isEmpty, terminalPaletteID.utf8.count <= 128,
                  !terminalPaletteID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ConfigurationError(L10n.text("catalog.invalid_terminal_color_scheme_id"))
            }
        }
    }
    public func matches(_ query: String) -> Bool {
        query.isEmpty || [name, group, ConnectionFolder.displayPath(group), host, username, kind.title, notes ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

public enum CommandMode: String, Codable, CaseIterable, Sendable {
    case preview, send, execute
    public var title: String {
        switch self { case .preview: L10n.text("catalog.preview_first"); case .send: L10n.text("catalog.send_without_enter"); case .execute: L10n.text("catalog.send_execute") }
    }
}
public struct QuickCommand: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var group: String
    public var text: String
    public var mode: CommandMode
    public var dangerous: Bool
    public var templateEnabled: Bool? = nil
    public var parameters: [CommandParameter]? = nil
    public var detail: String? = nil
    public var pinned: Bool? = nil
    public var secretReference: UUID? = nil
    public init(id: UUID = UUID(), name: String = "", group: String = CommandGroup.defaultName, text: String = "",
                mode: CommandMode = .preview, dangerous: Bool = false) {
        self.id = id; self.name = name; self.group = group; self.text = text
        self.mode = mode; self.dangerous = dangerous
    }
    public func validate() throws {
        try validateLabel(name, field: L10n.text("catalog.command_name")); try validateLabel(group, field: L10n.text("catalog.command_group"))
        guard (!text.isEmpty || secretReference != nil), text.utf8.count <= 65536 else { throw ConfigurationError(L10n.text("catalog.commands_must_be_1_65536_bytes")) }
        if secretReference != nil, (!text.isEmpty || mode != .send || templateEnabled == true) {
            throw ConfigurationError("敏感片段只能保存加密库引用并仅发送 / Sensitive snippets require a vault reference and send-only mode")
        }
        if let detail, detail.utf8.count > 4096 { throw ConfigurationError("说明不能超过 4096 字节 / Description is too long") }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" })
        else { throw ConfigurationError(L10n.text("catalog.commands_cannot_contain_esc_nul_carriage_returns_or_other")) }
        if templateEnabled == true {
            let names = CommandTemplate.names(in: text)
            guard !names.isEmpty, names.count <= 16 else { throw ConfigurationError("参数模板需要 1～16 个参数 / Templates need 1–16 parameters") }
            let definitions = parameters ?? []
            guard Set(definitions.map(\.name)).count == definitions.count,
                  definitions.allSatisfy({ names.contains($0.name) }) else { throw ConfigurationError("无效参数定义 / Invalid parameter definitions") }
        }
        if mode == .send && text.contains("\n") {
            throw ConfigurationError(L10n.text("catalog.send_without_enter_only_accepts_a_single_line_to"))
        }
    }
}
func validateLabel(_ value: String, field: String) throws {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.utf8.count <= 256,
          !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
        throw ConfigurationError(L10n.text("catalog.cannot_be_empty_exceed_256_bytes_or_contain_control", "\(field)"))
    }
}

public struct Catalog: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var connections: [ConnectionProfile] = []
    public var commands: [QuickCommand] = []
    /// Shortcut order is independent of the connection manager and recent connections.
    public var favoriteOrder: [UUID] = []
    public var terminalPalettes: [TerminalPalette] = []
    /// Explicit paths retain empty folders; legacy connection groups are also shown.
    public var connectionFolders: [String] = []
    /// Explicit folder colors; descendants inherit the nearest configured ancestor.
    public var connectionFolderColors: [String: UInt32] = [:]
    /// Independent names retain empty quick-command groups without changing command identities.
    public var commandGroups: [String] = []
    public init() {}
    private enum CodingKeys: String, CodingKey { case schemaVersion, connections, commands, favoriteOrder, terminalPalettes, connectionFolders, connectionFolderColors, commandGroups }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        connections = try values.decode([ConnectionProfile].self, forKey: .connections)
        commands = try values.decode([QuickCommand].self, forKey: .commands)
        favoriteOrder = try values.decodeIfPresent([UUID].self, forKey: .favoriteOrder) ?? []
        connectionFolders = try values.decodeIfPresent([String].self, forKey: .connectionFolders) ?? []
        connectionFolderColors = try values.decodeIfPresent([String: UInt32].self, forKey: .connectionFolderColors) ?? [:]
        commandGroups = try values.decodeIfPresent([String].self, forKey: .commandGroups) ?? []
        terminalPalettes = try values.decodeIfPresent([TerminalPalette].self, forKey: .terminalPalettes) ?? []
    }
    public func validate() throws {
        guard schemaVersion == 1 else { throw ConfigurationError(L10n.text("catalog.unsupported_configuration_version_back_up_the_original_file_before")) }
        guard connections.count <= 10000, commands.count <= 10000 else { throw ConfigurationError(L10n.text("catalog.the_number_of_configuration_entries_exceeds_the_limit")) }
        guard Set(connections.map(\.id)).count == connections.count, Set(commands.map(\.id)).count == commands.count
        else { throw ConfigurationError(L10n.text("catalog.the_configuration_contains_duplicate_ids")) }
        try connections.forEach { try $0.validate() }; try commands.forEach { try $0.validate() }
        guard connectionFolders.count <= 10000, Set(connectionFolders).count == connectionFolders.count else {
            throw ConfigurationError(L10n.text("catalog.the_configuration_contains_too_many_folders_or_duplicate_folders"))
        }
        try connectionFolders.forEach { try ConnectionFolder.validate($0) }
        let folders = Set(allConnectionFolders)
        guard connectionFolderColors.count <= 10000,
              connectionFolderColors.allSatisfy({ folders.contains($0.key) && $0.value <= 0xFFFFFF }) else {
            throw ConfigurationError(L10n.text("connection_folders.invalid_colors"))
        }
        try connectionFolderColors.keys.forEach { try ConnectionFolder.validate($0) }
        // Allow 10,000 legacy command groups plus the fixed default group.
        guard commandGroups.count <= 10001, Set(commandGroups).count == commandGroups.count else {
            throw ConfigurationError(L10n.text("command_groups.invalid_list"))
        }
        try commandGroups.forEach { try CommandGroup.validate($0) }
        guard terminalPalettes.count <= 1000, Set(terminalPalettes.map(\.id)).count == terminalPalettes.count,
              terminalPalettes.allSatisfy({ $0.id.hasPrefix("custom.") }) else {
            throw ConfigurationError(L10n.text("catalog.custom_color_schemes_exceed_the_limit_or_contain_invalid"))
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
        guard size <= Self.maximumFileBytes else { throw ConfigurationError(L10n.text("catalog.the_configuration_file_exceeds_8_mib_check_the_file")) }
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
        try catalog.validate(); return catalog
    }
    public func encoded(_ catalog: Catalog) throws -> Data {
        try catalog.validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(catalog)
        // A successful save must remain readable on the next launch. Check BEFORE replacing
        // the existing file, rather than discovering the size limit during the next load.
        guard data.count <= Self.maximumFileBytes else {
            throw ConfigurationError(L10n.text("catalog.saving_would_exceed_the_8_mib_configuration_limit_reduce"))
        }
        return data
    }
    public func save(_ catalog: Catalog) throws {
        let data = try encoded(catalog)
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Finish permissions, writing and flushing BEFORE the atomic commit. A post-commit
        // chmod error would otherwise make callers roll back passwords for an already-saved catalog.
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        let temporary = ".catalog-" + UUID().uuidString
        let fd = xs_create_at(directory, temporary)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = xs_unlink_at(directory, temporary) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        guard fchmod(fd, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try output.write(contentsOf: data); try output.synchronize(); try output.close()
        guard renameat(directory, temporary, directory, url.lastPathComponent) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

public enum CatalogLockError: LocalizedError, Equatable {
    case alreadyInUse
    case unavailable(Int32)
    public var errorDescription: String? {
        switch self {
        case .alreadyInUse: L10n.text("catalog.another_copy_of_docklark_is_using_this_configuration_quit")
        case .unavailable(let code): L10n.text("catalog.unable_to_lock_the_docklark_configuration_directory_system_error", "\(code)")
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
