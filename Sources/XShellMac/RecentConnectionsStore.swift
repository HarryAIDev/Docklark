import Foundation
import SessionCore

@MainActor
final class RecentConnectionsStore {
    static let shared = RecentConnectionsStore()
    static let changed = Notification.Name("Docklark.RecentConnectionsChanged")
    private let defaults: UserDefaults
    private let persists: Bool
    private(set) var value: RecentConnections
    init(defaults: UserDefaults = .standard, persists: Bool = true) {
        self.defaults = defaults; self.persists = persists
        value = (persists ? defaults.data(forKey: "Docklark.RecentConnections") : nil).flatMap { try? JSONDecoder().decode(RecentConnections.self, from: $0) } ?? RecentConnections()
    }
    func record(_ profile: ConnectionProfile, catalog: Catalog) {
        value.record(profile, catalog: catalog); save()
    }
    func reconcile(with catalog: Catalog) {
        let old = value; value.reconcile(with: catalog)
        if old != value { save() }
    }
    private func save() {
        if persists, let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: "Docklark.RecentConnections") }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}
