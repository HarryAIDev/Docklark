import Foundation

/// Parses connection data only. It never interprets a command line or stores credentials.
public struct QuickConnectTarget: Codable, Equatable, Sendable {
    public let host: String
    public let port: Int
    public let username: String?

    public init(_ text: String) throws {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let uri = address.lowercased().hasPrefix("ssh://")
        if uri { address.removeFirst(6) }
        guard !address.isEmpty, address.utf8.count <= 1024,
              !address.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              !address.contains(where: { "/?#\\".contains($0) }) else {
            throw ConfigurationError(L10n.text("quick_connect.enter_an_ssh_address_such_as_user_host_22"))
        }
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { throw ConfigurationError(L10n.text("quick_connect.an_ssh_address_can_contain_only_one")) }
        var user: String?
        if parts.count == 2 {
            let raw = String(parts[0])
            user = uri ? raw.removingPercentEncoding : raw
            guard let user, !user.isEmpty, !user.contains(where: { ":@/\\?#".contains($0) }),
                  !user.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
                throw ConfigurationError(L10n.text("quick_connect.enter_a_username_do_not_include_a_password_in"))
            }
        }
        let endpoint = String(parts.last!)
        let host: String
        var port = "22"
        if endpoint.hasPrefix("[") {
            guard let end = endpoint.firstIndex(of: "]") else { throw ConfigurationError(L10n.text("quick_connect.the_ipv6_address_is_missing_a_closing_bracket")) }
            host = String(endpoint[endpoint.index(after: endpoint.startIndex)..<end])
            let suffix = String(endpoint[endpoint.index(after: end)...])
            guard host.contains(":"), suffix.isEmpty || suffix.hasPrefix(":") else { throw ConfigurationError(L10n.text("quick_connect.use_the_ipv6_port_format")) }
            if !suffix.isEmpty { port = String(suffix.dropFirst()) }
        } else {
            let colonCount = endpoint.filter { $0 == ":" }.count
            if colonCount == 1, let colon = endpoint.firstIndex(of: ":") {
                host = String(endpoint[..<colon]); port = String(endpoint[endpoint.index(after: colon)...])
            } else { host = endpoint }
        }
        let checked = try SSHLaunchConfiguration(host: host, port: port, username: user ?? "placeholder", authentication: .password)
        self.host = checked.host; self.port = checked.port; username = user
    }

    public init(profile: ConnectionProfile) {
        host = profile.host; port = profile.port; username = profile.username
    }
    public var address: String {
        let server = host.contains(":") ? "[\(host)]" : host
        return "\(username.map { $0 + "@" } ?? "")\(server):\(port)"
    }
    public func profile(username suppliedUsername: String? = nil) throws -> ConnectionProfile {
        let checked = try SSHLaunchConfiguration(host: host, port: String(port), username: suppliedUsername ?? username ?? "", authentication: .password)
        let server = host.contains(":") ? "[\(host)]" : host
        var name = "\(checked.username)@\(server):\(port)"
        if name.utf8.count > 256 {
            while name.utf8.count > 253 { name.removeLast() }
            name += "…"
        }
        let profile = ConnectionProfile(name: name, kind: .direct,
            host: host, port: port, username: checked.username, favorite: false, authentication: .password)
        try profile.validate(); return profile
    }
}

public enum RecentConnection: Codable, Equatable, Sendable {
    case saved(UUID)
    case temporary(QuickConnectTarget)
}

public struct RecentConnections: Codable, Equatable, Sendable {
    public private(set) var entries: [RecentConnection] = []
    public private(set) var lastUsed: [String: Date]? = nil
    public init() {}
    public mutating func record(_ profile: ConnectionProfile, catalog: Catalog) {
        let entry: RecentConnection = catalog.connections.contains(where: { $0.id == profile.id })
            ? .saved(profile.id) : .temporary(QuickConnectTarget(profile: profile))
        entries.removeAll { $0 == entry }; entries.insert(entry, at: 0)
        entries = Array(entries.prefix(50))
        var dates = lastUsed ?? [:]; dates[Self.key(profile, catalog: catalog)] = Date()
        let retained = Set(entries.map { entry in
            switch entry { case .saved(let id): return "id:" + id.uuidString; case .temporary(let target): return "endpoint:" + target.address }
        })
        lastUsed = dates.filter { retained.contains($0.key) }
    }
    public func usedAt(_ profile: ConnectionProfile, catalog: Catalog) -> Date? { lastUsed?[Self.key(profile, catalog: catalog)] }
    public func isRecent(_ profile: ConnectionProfile, catalog: Catalog) -> Bool {
        let key = Self.key(profile, catalog: catalog)
        return entries.contains { entry in
            switch entry { case .saved(let id): return key == "id:" + id.uuidString; case .temporary(let target): return key == "endpoint:" + target.address }
        }
    }
    private static func key(_ profile: ConnectionProfile, catalog: Catalog) -> String {
        catalog.connections.contains(where: { $0.id == profile.id }) ? "id:" + profile.id.uuidString : "endpoint:" + QuickConnectTarget(profile: profile).address
    }
    public mutating func reconcile(with catalog: Catalog) {
        let ids = Set(catalog.connections.map(\.id))
        var seen: [RecentConnection] = []
        entries = Array(entries.filter { entry in
            if case .saved(let id) = entry, !ids.contains(id) { return false }
            if case .temporary(let target) = entry, (try? target.profile()) == nil { return false }
            guard !seen.contains(entry) else { return false }; seen.append(entry); return true
        }.prefix(50))
    }
    public func profiles(in catalog: Catalog, limit: Int = 10) -> [ConnectionProfile] {
        var result: [ConnectionProfile] = []
        var seenIDs = Set<UUID>()
        var temporaryTargets: [QuickConnectTarget] = []
        for entry in entries {
            switch entry {
            case .saved(let id):
                if let profile = catalog.connections.first(where: { $0.id == id }), seenIDs.insert(id).inserted { result.append(profile) }
            case .temporary(let target):
                guard !temporaryTargets.contains(target), let profile = try? target.profile() else { continue }
                temporaryTargets.append(target); result.append(profile)
            }
        }
        for profile in catalog.connections where profile.favorite && !seenIDs.contains(profile.id) {
            guard !temporaryTargets.contains(QuickConnectTarget(profile: profile)) else { continue }
            seenIDs.insert(profile.id); result.append(profile)
        }
        return Array(result.prefix(max(0, limit)))
    }
}
