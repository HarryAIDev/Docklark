import Foundation

public struct TerminalTextRule: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var pattern: String
    public var regularExpression = false
    public var caseSensitive = false
    public var enabled = true
    public var foreground: UInt32 = 0xCC3333
    public var background: UInt32? = nil
    public var notify = false
    public var cooldown: Double = 30
    public init(name: String, pattern: String) { self.name = name; self.pattern = pattern }
    public func validate() throws {
        guard !name.isEmpty, name.utf8.count <= 256, !pattern.isEmpty, pattern.utf8.count <= 2048,
              foreground <= 0xFFFFFF, background == nil || background! <= 0xFFFFFF,
              cooldown.isFinite, (1...3600).contains(cooldown) else {
            throw ConfigurationError("无效匹配规则 / Invalid matching rule")
        }
        _ = try compiled()
    }
    public func compiled() throws -> NSRegularExpression {
        try NSRegularExpression(pattern: regularExpression ? pattern : NSRegularExpression.escapedPattern(for: pattern),
            options: caseSensitive ? [] : [.caseInsensitive])
    }
}

public struct TerminalRuleSet: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var rules: [TerminalTextRule] = []
    public init(name: String, rules: [TerminalTextRule] = []) { self.name = name; self.rules = rules }
}

/// Only non-secret choices enter the connection catalog. Missing fields preserve old catalogs.
public struct ConnectionWorkbenchSettings: Codable, Equatable, Sendable {
    public var highlightSetID: UUID?
    public var logOnConnect: Bool?
    public var logTimestamps: Bool?
    public var autoReconnect: Bool?
    public var commandGroup: String?
    public var jumpHosts: [UUID]?
    public init() {}
}

public struct WorkflowStep: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case send, execute, waitText, waitRegex, input, pause }
    public var id = UUID()
    public var kind: Kind
    public var text: String
    public var timeout: Double = 30
    public var requiresConfirmation: Bool? = nil
    public init(_ kind: Kind, _ text: String = "", timeout: Double = 30) { self.kind = kind; self.text = text; self.timeout = timeout }
}

public struct TerminalWorkflow: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var steps: [WorkflowStep]
    public init(name: String, steps: [WorkflowStep] = []) { self.name = name; self.steps = steps }
    public func validate() throws {
        guard !name.isEmpty, name.utf8.count <= 256, (1...100).contains(steps.count) else { throw ConfigurationError("流程需要名称和 1～100 个步骤 / A workflow needs a name and 1–100 steps") }
        for step in steps {
            guard step.text.utf8.count <= 65536, step.timeout.isFinite, (1...3600).contains(step.timeout),
                  !step.text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }),
                  ![.waitText, .waitRegex, .send, .execute].contains(step.kind) || !step.text.isEmpty else {
                throw ConfigurationError("无效流程步骤 / Invalid workflow step")
            }
            if step.kind == .send && step.text.contains("\n") { throw ConfigurationError("仅发送步骤必须为单行 / Send-only steps must be single-line") }
            if step.kind == .waitRegex { _ = try NSRegularExpression(pattern: step.text) }
        }
    }
}

public struct WorkbenchConfiguration: Codable, Equatable, Sendable {
    public var version = 1
    public var highlightSets: [TerminalRuleSet] = []
    public var defaultHighlightSetID: UUID?
    public var alerts: [TerminalTextRule] = []
    public var workflows: [TerminalWorkflow] = []
    public var templates: [ConnectionTemplate]? = nil
    public init() {}
    public func validate() throws {
        guard version == 1, highlightSets.count <= 100, alerts.count <= 100, workflows.count <= 100,
              Set(highlightSets.map(\.id)).count == highlightSets.count,
              Set(alerts.map(\.id)).count == alerts.count, Set(workflows.map(\.id)).count == workflows.count else {
            throw ConfigurationError("无效工作台配置 / Invalid workbench configuration")
        }
        for set in highlightSets {
            guard !set.name.isEmpty, set.name.utf8.count <= 256, set.rules.count <= 100,
                  Set(set.rules.map(\.id)).count == set.rules.count else { throw ConfigurationError("无效高亮规则集 / Invalid highlight set") }
            try set.rules.forEach { try $0.validate() }
        }
        try alerts.forEach { try $0.validate() }; try workflows.forEach { try $0.validate() }
        guard (templates?.count ?? 0) <= 100 else { throw ConfigurationError("连接模板过多 / Too many connection templates") }
        try templates?.forEach { try $0.options.validate() }
    }
}

public struct ConnectionTemplate: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var username: String
    public var port: Int
    public var authentication: SSHAuthenticationMethod
    public var identityFile: String
    public var group: String
    public var paletteID: String?
    public var options: ConnectionOptions
    public init(name: String, profile: ConnectionProfile) {
        self.name = name; username = profile.username; port = profile.port; authentication = profile.authenticationMethod
        identityFile = profile.identityFile; group = profile.group; paletteID = profile.terminalPaletteID
        options = profile.sshOptions ?? ConnectionOptions(); options.forwards = nil
    }
    public func profile() -> ConnectionProfile {
        ConnectionProfile(port: port, username: username, identityFile: identityFile, group: group,
            authentication: authentication, terminalPaletteID: paletteID, sshOptions: options)
    }
}

public enum ConnectionRoute {
    /// Flatten explicitly referenced routes; never infer a route from terminal text.
    public static func resolve(_ profile: ConnectionProfile, catalog: Catalog) throws -> [ConnectionProfile] {
        var route: [ConnectionProfile] = [], visiting = Set<UUID>(), seen = Set<UUID>()
        func append(_ item: ConnectionProfile) throws {
            guard !visiting.contains(item.id), route.count < 8 else { throw ConfigurationError("跳板路径循环或超过 8 跳 / Cyclic route or more than 8 hops") }
            visiting.insert(item.id)
            for id in item.workbench?.jumpHosts ?? [] {
                guard let hop = catalog.connections.first(where: { $0.id == id }) else { throw ConfigurationError("跳板连接已删除 / A jump host was deleted") }
                try append(hop)
            }
            visiting.remove(item.id)
            guard seen.insert(item.id).inserted else { throw ConfigurationError("跳板路径包含重复主机 / Duplicate host in route") }
            guard route.count < 8 else { throw ConfigurationError("跳板路径超过 8 跳 / More than 8 hops") }
            try item.validate(); route.append(item)
        }
        try append(profile)
        return route
    }
}
