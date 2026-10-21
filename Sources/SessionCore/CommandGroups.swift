import Foundation

/// Flat catalog names. Slashes have no hierarchy semantics, and stored names are never translated.
public enum CommandGroup {
    public static let defaultName = "常用"

    public static func displayName(_ name: String) -> String {
        name == defaultName ? L10n.text("command_groups.default") : name
    }

    public static func validate(_ name: String) throws {
        try validateLabel(name, field: L10n.text("catalog.command_group"))
    }

    public static func normalizedName(_ name: String) throws -> String {
        // Do not turn a pasted control character into a valid name by trimming it away.
        guard !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationError(L10n.text("catalog.cannot_be_empty_exceed_256_bytes_or_contain_control", L10n.text("catalog.command_group")))
        }
        let result = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try validate(result)
        return result
    }
}

extension Catalog {
    public var allCommandGroups: [String] {
        let custom = Set(commandGroups + commands.map(\.group)).subtracting([CommandGroup.defaultName])
        return [CommandGroup.defaultName] + custom.sorted {
            let comparison = $0.localizedStandardCompare($1)
            return comparison == .orderedSame ? $0 < $1 : comparison == .orderedAscending
        }
    }

    /// Call before removing/moving commands so a legacy group's last command does not erase it.
    public mutating func retainCommandGroups() {
        commandGroups = allCommandGroups
    }

    public mutating func addCommandGroup(_ name: String) throws {
        let name = try CommandGroup.normalizedName(name)
        guard !allCommandGroups.contains(name) else { throw ConfigurationError(L10n.text("command_groups.duplicate")) }
        var next = self
        next.retainCommandGroups(); next.commandGroups.append(name)
        try next.validate(); self = next
    }

    public mutating func renameCommandGroup(_ name: String, to destination: String) throws {
        try requireEditableCommandGroup(name)
        let destination = try CommandGroup.normalizedName(destination)
        guard destination != name else { return }
        guard !allCommandGroups.contains(destination) else { throw ConfigurationError(L10n.text("command_groups.duplicate")) }
        var next = self
        next.retainCommandGroups()
        next.commandGroups = next.commandGroups.map { $0 == name ? destination : $0 }
        for index in next.commands.indices where next.commands[index].group == name {
            next.commands[index].group = destination
        }
        try next.validate(); self = next
    }

    public mutating func removeCommandGroup(_ name: String, movingCommandsTo destination: String) throws {
        try requireEditableCommandGroup(name)
        guard destination != name, allCommandGroups.contains(destination) else {
            throw ConfigurationError(L10n.text("command_groups.choose_destination"))
        }
        var next = self
        next.retainCommandGroups(); next.commandGroups.removeAll { $0 == name }
        for index in next.commands.indices where next.commands[index].group == name {
            next.commands[index].group = destination
        }
        try next.validate(); self = next
    }

    public mutating func moveCommands(_ ids: Set<UUID>, to destination: String) throws {
        guard allCommandGroups.contains(destination) else { throw ConfigurationError(L10n.text("command_groups.choose_destination")) }
        guard ids.isSubset(of: Set(commands.map(\.id))) else { throw ConfigurationError(L10n.text("command_groups.selection_changed")) }
        var next = self
        next.retainCommandGroups()
        for index in next.commands.indices where ids.contains(next.commands[index].id) {
            next.commands[index].group = destination
        }
        try next.validate(); self = next
    }

    private func requireEditableCommandGroup(_ name: String) throws {
        guard name != CommandGroup.defaultName else { throw ConfigurationError(L10n.text("command_groups.default_protected")) }
        guard allCommandGroups.contains(name) else { throw ConfigurationError(L10n.text("command_groups.missing")) }
    }
}
