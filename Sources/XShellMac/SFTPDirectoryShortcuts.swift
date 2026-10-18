import AppKit
import SessionCore
import UniformTypeIdentifiers

/// Stable across reconnects, without retaining a socket, generation or credential.
enum SFTPDirectoryScope: Codable, Equatable {
    case local
    case remote(host: String, port: Int, username: String)

    init(endpoint: SFTPEndpoint) {
        self = .remote(host: endpoint.host.lowercased(), port: endpoint.port, username: endpoint.username)
    }
}

struct SFTPDirectoryShortcuts: Codable, Equatable {
    var favorites: [SFTPRemotePath] = []
    var recent: [SFTPRemotePath] = []
}

@MainActor
final class SFTPDirectoryShortcutsStore {
    static let preferenceKey = "Docklark.SFTP.DirectoryShortcuts.v2"
    static let legacyPreferenceKey = "Docklark.SFTP.DirectoryShortcuts"
    private struct LegacyValue: Decodable { let favorites: [String]; let recent: [String] }
    private struct LegacyRecord: Decodable { let scope: SFTPDirectoryScope; let value: LegacyValue }
    private struct Record: Codable {
        let scope: SFTPDirectoryScope
        var value: SFTPDirectoryShortcuts
    }
    private let defaults: UserDefaults
    private let persists: Bool
    private var transient: [Record] = []

    init(defaults: UserDefaults = .standard, persists: Bool = true) {
        self.defaults = defaults; self.persists = persists
    }
    // Read before each operation so two open windows never overwrite each other's edits.
    private var records: [Record] {
        guard persists else { return transient }
        if let data = defaults.data(forKey: Self.preferenceKey) {
            return (try? JSONDecoder().decode([Record].self, from: data)) ?? []
        }
        guard let data = defaults.data(forKey: Self.legacyPreferenceKey),
              let legacy = try? JSONDecoder().decode([LegacyRecord].self, from: data) else { return [] }
        let migrated = legacy.map { record in
            Record(scope: record.scope, value: SFTPDirectoryShortcuts(
                favorites: record.value.favorites.map { SFTPRemotePath($0) }.filter(Self.isDirectoryPath),
                recent: Array(record.value.recent.map { SFTPRemotePath($0) }.filter(Self.isDirectoryPath).prefix(10))))
        }
        if let data = try? JSONEncoder().encode(migrated) { defaults.set(data, forKey: Self.preferenceKey) }
        return migrated
    }
    func shortcuts(for scope: SFTPDirectoryScope) -> SFTPDirectoryShortcuts {
        records.first { $0.scope == scope }?.value ?? SFTPDirectoryShortcuts()
    }
    func recordVisit(_ path: SFTPRemotePath, in scope: SFTPDirectoryScope) {
        guard Self.isDirectoryPath(path), scope != .local || path.utf8 != nil else { return }
        update(scope) {
            $0.recent.removeAll { $0 == path }
            $0.recent.insert(path, at: 0)
            $0.recent = Array($0.recent.prefix(10))
        }
    }
    func setFavorite(_ path: SFTPRemotePath, in scope: SFTPDirectoryScope, saved: Bool) {
        guard Self.isDirectoryPath(path), scope != .local || path.utf8 != nil else { return }
        update(scope) {
            if saved {
                if !$0.favorites.contains(path) { $0.favorites.append(path) }
            } else { $0.favorites.removeAll { $0 == path } }
        }
    }
    func recordVisit(_ path: String, in scope: SFTPDirectoryScope) { recordVisit(SFTPRemotePath(path), in: scope) }
    func setFavorite(_ path: String, in scope: SFTPDirectoryScope, saved: Bool) { setFavorite(SFTPRemotePath(path), in: scope, saved: saved) }
    func clearRecent(in scope: SFTPDirectoryScope) { update(scope) { $0.recent = [] } }
    private static func isDirectoryPath(_ path: SFTPRemotePath) -> Bool {
        path.isAbsolute && (try? SFTPPath.validate(path)) != nil
    }
    private func update(_ scope: SFTPDirectoryScope, _ change: (inout SFTPDirectoryShortcuts) -> Void) {
        var records = records
        let index: Int
        if let found = records.firstIndex(where: { $0.scope == scope }) { index = found }
        else { index = records.count; records.append(Record(scope: scope, value: SFTPDirectoryShortcuts())) }
        change(&records[index].value)
        if persists {
            if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: Self.preferenceKey) }
        } else { transient = records }
    }
}

struct SFTPDirectoryLocation {
    enum Icon {
        case computer, server, volume, folder, home
        case standardFolder(FileManager.SearchPathDirectory)
    }
    let title: String
    let path: String
    let icon: Icon

    static func localLocations(fileManager: FileManager = .default) -> [Self] {
        var result = [Self(title: L10n.text("sftp.locations.computer"), path: "/Volumes", icon: .computer)]
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let volumes = [root] + (fileManager.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeLocalizedNameKey], options: [.skipHiddenVolumes]) ?? [])
        var seen = Set<String>()
        for url in volumes where seen.insert(url.path).inserted {
            let name = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
                ?? (url.path == "/" ? L10n.text("sftp.locations.root") : url.lastPathComponent)
            result.append(Self(title: name, path: url.path, icon: .volume))
        }
        let folders: [(FileManager.SearchPathDirectory, String)] = [
            (.desktopDirectory, "desktop"), (.downloadsDirectory, "downloads"), (.documentDirectory, "documents"),
            (.picturesDirectory, "pictures"), (.musicDirectory, "music"), (.moviesDirectory, "movies")
        ]
        for (folder, key) in folders {
            guard let url = fileManager.urls(for: folder, in: .userDomainMask).first else { continue }
            var directory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else { continue }
            result.append(Self(title: L10n.text("sftp.locations." + key), path: url.path, icon: .standardFolder(folder)))
        }
        result.append(Self(title: L10n.text("sftp_file_pane.home"), path: NSHomeDirectory(), icon: .home))
        return result
    }

    /// Use the same full-color icons as Finder. Remote paths are never queried on this Mac.
    @MainActor
    static func image(for icon: Icon, localPath: String? = nil) -> NSImage {
        func folderIcon(at path: String?) -> NSImage {
            guard let path, FileManager.default.fileExists(atPath: path) else { return NSWorkspace.shared.icon(for: .folder) }
            return NSWorkspace.shared.icon(forFile: path)
        }
        let source: NSImage
        switch icon {
        case .computer: source = NSImage(named: NSImage.computerName) ?? NSWorkspace.shared.icon(for: .folder)
        case .server: source = NSImage(named: NSImage.networkName) ?? NSWorkspace.shared.icon(for: .folder)
        case .volume:
            source = localPath.map { NSWorkspace.shared.icon(forFile: $0) }
                ?? NSWorkspace.shared.icon(for: UTType("public.volume") ?? .folder)
        case .standardFolder(let directory):
            source = folderIcon(at: FileManager.default.urls(for: directory, in: .userDomainMask).first?.path)
        case .home: source = folderIcon(at: localPath == nil ? nil : NSHomeDirectory())
        case .folder: source = folderIcon(at: localPath)
        }
        guard let image = source.copy() as? NSImage else { return source }
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
