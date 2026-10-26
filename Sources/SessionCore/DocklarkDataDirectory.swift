import Foundation
import CSafeFiles
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct DocklarkDataPaths: Sendable {
    public let support: URL
    public init(support: URL) { self.support = support.standardizedFileURL }
    public static var standard: Self {
        Self(support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
    }
    public var directory: URL { support.appendingPathComponent("Docklark", isDirectory: true) }
    /// Compatibility input and migration backup only. Never a second live configuration store.
    public var legacyDirectory: URL { support.appendingPathComponent("XShellMac", isDirectory: true) }
    public var catalog: URL { directory.appendingPathComponent("catalog.json") }
    public var keys: URL { directory.appendingPathComponent("Keys", isDirectory: true) }
}

/// Retain this lease for the application's entire lifetime, including legacy mutual exclusion.
public final class DocklarkDataLease {
    private let locks: [CatalogLock]
    public let migrated: Bool
    fileprivate init(locks: [CatalogLock], migrated: Bool) { self.locks = locks; self.migrated = migrated }
}

public enum DocklarkDataMigration {
    public enum Phase { case copied, rewritten, validated, beforePublish }
    public static let markerName = ".docklark-data.json"
    private static let lockNames: Set<String> = ["catalog.lock", "application.lock"]
    private struct Marker: Codable {
        var format = "Docklark.data"
        var version = 1
        let source: String
        let completedAt: Date
    }
    private struct SavedWorkspaces: Decodable {
        let version: Int
        let last: WorkspaceSnapshot?
        let saved: [WorkspaceSnapshot]
    }
    private static func error(_ detail: String) -> ConfigurationError {
        ConfigurationError("Docklark 数据目录未启用，原数据已保留 / Data directory was not activated; original data is preserved.\n" + detail)
    }
    private static func attributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let failure as NSError where failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError { return nil }
    }
    private static func require(_ url: URL, type: FileAttributeType) throws {
        guard let info = try attributes(url), info[.type] as? FileAttributeType == type,
              (info[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid() else {
            throw error("不支持的文件类型、链接或所有者 / Unexpected file type, link or owner: \(url.path)")
        }
    }
    private static func children(_ url: URL) throws -> [URL] {
        try require(url, type: .typeDirectory)
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Must run before CatalogStore or SSHKeyLibrary are used. Explicit test/preview catalogs bypass it.
    /// The callback permits deterministic failure injection without touching a real user's directory.
    public static func prepare(paths: DocklarkDataPaths = .standard,
                               checkpoint: ((Phase) throws -> Void)? = nil) throws -> DocklarkDataLease {
        let manager = FileManager.default
        if try attributes(paths.support) == nil {
            try manager.createDirectory(at: paths.support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try require(paths.support, type: .typeDirectory)
        // Kept outside the destination so an entire new directory can be atomically published.
        var locks = [try CatalogLock(url: paths.support.appendingPathComponent(".docklark-data.lock"))]
        let hasLegacy = try attributes(paths.legacyDirectory) != nil
        if hasLegacy {
            try require(paths.legacyDirectory, type: .typeDirectory)
            for name in ["application.lock", "catalog.lock"] {
                locks.append(try CatalogLock(url: paths.legacyDirectory.appendingPathComponent(name)))
            }
        }
        if try attributes(paths.directory) != nil {
            try require(paths.directory, type: .typeDirectory)
            let marker = paths.directory.appendingPathComponent(markerName)
            if try attributes(marker) != nil {
                let value = try JSONDecoder().decode(Marker.self, from: read(marker, maximum: 16384))
                guard value.format == "Docklark.data", value.version == 1, ["legacy", "fresh"].contains(value.source) else {
                    throw error("无法识别迁移记录 / Unrecognized migration record: \(marker.path)")
                }
                locks.append(try CatalogLock(url: paths.directory.appendingPathComponent("application.lock")))
                return DocklarkDataLease(locks: locks, migrated: false)
            }
            guard try children(paths.directory).isEmpty else {
                throw error("新目录已有数据，不会覆盖或合并。请先备份并处理目录冲突 / Destination already contains data; resolve the conflict first.\n\(paths.directory.path)\n\(paths.legacyDirectory.path)")
            }
        }
        let stage = paths.support.appendingPathComponent(".docklark-migration-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var published = false
        defer { if !published { try? manager.removeItem(at: stage) } }
        if hasLegacy { try copyContents(from: paths.legacyDirectory, to: stage, root: true) }
        try checkpoint?(.copied)
        try rewriteKeyReferences(in: stage.appendingPathComponent("catalog.json"), collection: "connections", paths: paths, stage: stage)
        try rewriteKeyReferences(in: stage.appendingPathComponent("workbench.json"), collection: "templates", paths: paths, stage: stage)
        try checkpoint?(.rewritten)
        try validate(stage)
        try checkpoint?(.validated)
        let marker = Marker(source: hasLegacy ? "legacy" : "fresh", completedAt: Date())
        try write(JSONEncoder().encode(marker), to: stage.appendingPathComponent(markerName))
        let stageFD = xs_open_directory(stage.path)
        guard stageFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let synchronized = fsync(stageFD); let syncError = errno; close(stageFD)
        guard synchronized == 0 else { throw POSIXError(POSIXErrorCode(rawValue: syncError) ?? .EIO) }
        try checkpoint?(.beforePublish)
        let parent = xs_open_directory(paths.support.path)
        guard parent >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(parent) }
        // rmdir only removes an empty directory. Never recursively delete an existing destination.
        if try attributes(paths.directory) != nil, rmdir(paths.directory.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard xs_publish_directory_at(parent, stage.lastPathComponent, paths.directory.lastPathComponent) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        published = true
        _ = fsync(parent)
        locks.append(try CatalogLock(url: paths.directory.appendingPathComponent("application.lock")))
        return DocklarkDataLease(locks: locks, migrated: hasLegacy)
    }

    private static func copyContents(from source: URL, to target: URL, root: Bool) throws {
        for child in try children(source) {
            if root && lockNames.contains(child.lastPathComponent) { continue }
            let destination = target.appendingPathComponent(child.lastPathComponent)
            let kind = try attributes(child)?[.type] as? FileAttributeType
            switch kind {
            case .typeDirectory:
                try require(child, type: .typeDirectory)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try copyContents(from: child, to: destination, root: false)
            case .typeRegular:
                try require(child, type: .typeRegular)
                try FileManager.default.copyItem(at: child, to: destination)
                try require(destination, type: .typeRegular)
                guard FileManager.default.contentsEqual(atPath: child.path, andPath: destination.path) else {
                    throw error("复制校验失败 / Copy verification failed: \(child.lastPathComponent)")
                }
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                let file = try FileHandle(forWritingTo: destination); defer { try? file.close() }; try file.synchronize()
            default: throw error("迁移不会跟随链接或复制特殊文件 / Links and special files are not migrated: \(child.path)")
            }
        }
        let fd = xs_open_directory(target.path)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }; guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    private static func read(_ url: URL, maximum: Int = 8 * 1024 * 1024) throws -> Data {
        try require(url, type: .typeRegular)
        var size: Int64 = 0; let fd = xs_open_read(url.path, &size)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? file.close() }
        guard size <= maximum else { throw error("配置文件过大 / Configuration file is too large: \(url.lastPathComponent)") }
        let data = try file.readToEnd() ?? Data()
        guard data.count <= maximum else { throw error("配置文件过大 / Configuration file is too large") }
        return data
    }
    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let file = try FileHandle(forWritingTo: url); defer { try? file.close() }; try file.synchronize()
    }
    private static func rewriteKeyReferences(in url: URL, collection: String, paths: DocklarkDataPaths, stage: URL) throws {
        guard try attributes(url) != nil else { return }
        guard var object = try JSONSerialization.jsonObject(with: read(url)) as? [String: Any] else { throw error("无效配置 / Invalid configuration: \(url.lastPathComponent)") }
        guard var entries = object[collection] as? [[String: Any]] else { return }
        let prefix = paths.legacyDirectory.appendingPathComponent("Keys").path + "/"
        var changed = false
        for index in entries.indices {
            guard let value = entries[index]["identityFile"] as? String, value.hasPrefix("/") else { continue }
            let normalized = URL(fileURLWithPath: value).standardizedFileURL.path
            guard normalized.hasPrefix(prefix) else { continue }
            let suffix = String(normalized.dropFirst(prefix.count))
            try require(stage.appendingPathComponent("Keys").appendingPathComponent(suffix), type: .typeRegular)
            entries[index]["identityFile"] = paths.keys.appendingPathComponent(suffix).path; changed = true
        }
        if changed {
            object[collection] = entries
            try write(JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]), to: url)
        }
    }
    private static func validate(_ directory: URL) throws {
        let catalog = directory.appendingPathComponent("catalog.json")
        if try attributes(catalog) != nil { try JSONDecoder().decode(Catalog.self, from: read(catalog)).validate() }
        let workbench = directory.appendingPathComponent("workbench.json")
        if try attributes(workbench) != nil { try JSONDecoder().decode(WorkbenchConfiguration.self, from: read(workbench)).validate() }
        let snapshots = directory.appendingPathComponent("workspaces.json")
        if try attributes(snapshots) != nil {
            let value = try JSONDecoder().decode(SavedWorkspaces.self, from: read(snapshots, maximum: 4 * 1024 * 1024))
            guard value.version == 1, value.saved.count <= 50 else { throw error("无效工作区 / Invalid workspaces") }
            try value.last?.validate(); try value.saved.forEach { try $0.validate() }
        }
        let keys = directory.appendingPathComponent("Keys")
        if try attributes(keys) != nil { _ = try SSHKeyLibrary(directory: keys).records() }
    }
}
