import Foundation

/// A standalone plaintext format. Vault-backed snippets never enter this archive.
public struct QuickCommandArchive: Codable, Sendable {
    public static let maximumBytes = 8 * 1024 * 1024
    public var format = "Docklark.quickCommands"
    public var version = 1
    public var groups: [String]
    public var commands: [QuickCommand]

    public init(catalog: Catalog) {
        groups = catalog.allCommandGroups
        commands = catalog.commands.filter { $0.secretReference == nil }
    }

    public func validate() throws {
        guard format == "Docklark.quickCommands", version == 1 else {
            throw ConfigurationError(L10n.text("command_archive.unsupported_format"))
        }
        guard commands.allSatisfy({ $0.secretReference == nil }) else {
            throw ConfigurationError(L10n.text("command_archive.sensitive_reference"))
        }
        var check = Catalog(); check.commands = commands; check.commandGroups = groups
        try check.validate()
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else {
            throw ConfigurationError(L10n.text("command_archive.size_limit"))
        }
        return data
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else {
            throw ConfigurationError(L10n.text("command_archive.size_limit"))
        }
        let archive: Self
        do { archive = try JSONDecoder().decode(Self.self, from: data) }
        catch { throw ConfigurationError(L10n.text("command_archive.invalid_json")) }
        try archive.validate()
        return archive
    }

    public func appending(to catalog: Catalog) throws -> QuickCommandImportResult {
        try validate()
        var next = catalog
        next.commandGroups = Array(Set(catalog.allCommandGroups + groups + commands.map(\.group)))
        next.retainCommandGroups()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        func contentKey(_ command: QuickCommand) throws -> Data {
            var copy = command
            // Identity collisions must not make repeated imports duplicate the same content.
            copy.id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            return try encoder.encode(copy)
        }
        var contents = Set(try catalog.commands.filter { $0.secretReference == nil }.map(contentKey))
        var usedIDs = Set(catalog.commands.map(\.id)).union(commands.map(\.id))
        let existingIDs = Set(catalog.commands.map(\.id))
        var importedIDs: [UUID] = []
        for command in commands {
            guard try contents.insert(contentKey(command)).inserted else { continue }
            var copy = command
            if existingIDs.contains(copy.id) {
                repeat { copy.id = UUID() } while usedIDs.contains(copy.id)
            }
            usedIDs.insert(copy.id); importedIDs.append(copy.id)
            next.commands.append(copy)
        }
        try next.validate()
        return QuickCommandImportResult(catalog: next, importedIDs: importedIDs,
                                        skippedCount: commands.count - importedIDs.count)
    }
}

public struct QuickCommandImportResult: Sendable {
    public let catalog: Catalog
    public let importedIDs: [UUID]
    public let skippedCount: Int
}
