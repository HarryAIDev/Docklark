import AppKit
import SessionCore

@MainActor
final class WorkbenchStore {
    static let changed = Notification.Name("Docklark.WorkbenchChanged")
    private static var stores: [URL: WorkbenchStore] = [:]
    static func forCatalog(_ catalog: CatalogStore) -> WorkbenchStore {
        let directory = catalog.file.url.deletingLastPathComponent()
        if let store = stores[directory] { return store }
        let store = WorkbenchStore(directory: directory); stores[directory] = store; return store
    }
    let directory: URL
    private(set) var value = WorkbenchConfiguration()
    private(set) var error: String?
    var url: URL { directory.appendingPathComponent("workbench.json") }
    var transcriptDirectory: URL { directory.appendingPathComponent("Session Logs", isDirectory: true) }
    init(directory: URL) {
        self.directory = directory
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                guard data.count <= 8 * 1024 * 1024 else { throw ConfigurationError("工作台配置过大 / Workbench file too large") }
                value = try JSONDecoder().decode(WorkbenchConfiguration.self, from: data); try value.validate()
            }
        } catch { value = WorkbenchConfiguration(); self.error = error.localizedDescription }
    }
    @discardableResult
    func modify(_ body: (inout WorkbenchConfiguration) throws -> Void) -> Bool {
        guard error == nil else { message(toolText("工作台配置只读", "Workbench configuration is read-only"), error ?? ""); return false }
        do {
            var next = value; try body(&next); try next.validate()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(next).write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            value = next; NotificationCenter.default.post(name: Self.changed, object: self); return true
        } catch { message(toolText("未保存工作台配置", "Workbench settings were not saved"), error.localizedDescription); return false }
    }
}

@MainActor
final class WorkspaceSnapshotStore {
    private static var stores: [URL: WorkspaceSnapshotStore] = [:]
    static func forCatalog(_ store: CatalogStore) -> WorkspaceSnapshotStore {
        let directory = store.file.url.deletingLastPathComponent()
        if let value = stores[directory] { return value }
        let value = WorkspaceSnapshotStore(directory: directory); stores[directory] = value; return value
    }
    struct Contents: Codable { var version = 1; var last: WorkspaceSnapshot?; var saved: [WorkspaceSnapshot] = [] }
    let url: URL
    private(set) var contents = Contents()
    private(set) var error: String?
    init(directory: URL) {
        url = directory.appendingPathComponent("workspaces.json")
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                guard data.count <= 4 * 1024 * 1024 else { throw ConfigurationError("工作区文件过大 / Workspace file too large") }
                contents = try JSONDecoder().decode(Contents.self, from: data)
                guard contents.version == 1, contents.saved.count <= 50 else { throw ConfigurationError("无效工作区文件 / Invalid workspace file") }
                try contents.last?.validate(); try contents.saved.forEach { try $0.validate() }
            }
        } catch { contents = Contents(); self.error = error.localizedDescription }
    }
    @discardableResult
    func save(_ snapshot: WorkspaceSnapshot, named: Bool) -> Bool {
        guard error == nil else { return false }
        do {
            try snapshot.validate(); var next = contents
            if named {
                if let index = next.saved.firstIndex(where: { $0.name == snapshot.name }) { next.saved[index] = snapshot }
                else { guard next.saved.count < 50 else { throw ConfigurationError("最多保存 50 个工作区 / At most 50 workspaces") }; next.saved.append(snapshot) }
            } else { next.last = snapshot }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(next).write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            contents = next; return true
        } catch { self.error = error.localizedDescription; return false }
    }
}
