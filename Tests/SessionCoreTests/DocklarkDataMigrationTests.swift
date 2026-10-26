import Foundation
import XCTest
@testable import SessionCore

final class DocklarkDataMigrationTests: XCTestCase {
    private func paths() throws -> DocklarkDataPaths {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-migration-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return DocklarkDataPaths(support: root)
    }
    private func write(_ value: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(value.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func seed(_ paths: DocklarkDataPaths) throws -> ConnectionProfile {
        let key = paths.legacyDirectory.appendingPathComponent("Keys/test-fixture/key")
        try write("disposable migration test bytes", to: key)
        let profile = ConnectionProfile(name: "迁移测试", host: "example.invalid", username: "demo", identityFile: key.path, authentication: .privateKey)
        var catalog = Catalog(); catalog.connections = [profile]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(catalog)) as? [String: Any])
        json["futureExtension"] = ["preserve": true]
        var profiles = try XCTUnwrap(json["connections"] as? [[String: Any]])
        profiles[0]["futureProfileField"] = "preserve"; json["connections"] = profiles
        try JSONSerialization.data(withJSONObject: json).write(to: paths.legacyDirectory.appendingPathComponent("catalog.json"))
        var workbench = WorkbenchConfiguration(); workbench.templates = [ConnectionTemplate(name: "模板", profile: profile)]
        try JSONEncoder().encode(workbench).write(to: paths.legacyDirectory.appendingPathComponent("workbench.json"))
        try write("{\"version\":1,\"saved\":[]}", to: paths.legacyDirectory.appendingPathComponent("workspaces.json"))
        try write("retained log", to: paths.legacyDirectory.appendingPathComponent("Session Logs/test.log"))
        try write("retained unknown file", to: paths.legacyDirectory.appendingPathComponent("future/data.bin"))
        return profile
    }
    func testFreshInstallUsesDynamicRootWithoutCreatingLegacyDirectory() throws {
        let paths = try paths(), lease = try DocklarkDataMigration.prepare(paths: paths)
        XCTAssertFalse(lease.migrated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.legacyDirectory.path))
        XCTAssertTrue(paths.catalog.path.hasPrefix(paths.support.path))
        XCTAssertEqual(paths.catalog.lastPathComponent, "catalog.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.directory.appendingPathComponent(DocklarkDataMigration.markerName).path))
        withExtendedLifetime(lease) {}
    }
    func testWholeDirectoryAndReferencesMigrateWithoutChangingBackupOrIdentity() throws {
        let paths = try paths(), profile = try seed(paths)
        let original = try Data(contentsOf: paths.legacyDirectory.appendingPathComponent("catalog.json"))
        let lease = try DocklarkDataMigration.prepare(paths: paths)
        XCTAssertTrue(lease.migrated)
        let catalog = try CatalogFile(url: paths.catalog).load(), migrated = try XCTUnwrap(catalog.connections.first)
        XCTAssertEqual(migrated.id, profile.id); XCTAssertEqual(migrated.credentialAccount, profile.credentialAccount)
        XCTAssertEqual(migrated.identityFile, paths.keys.appendingPathComponent("test-fixture/key").path)
        XCTAssertEqual(try Data(contentsOf: paths.legacyDirectory.appendingPathComponent("catalog.json")), original)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: migrated.identityFile)), Data("disposable migration test bytes".utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.catalog)) as? [String: Any])
        XCTAssertEqual((json["futureExtension"] as? [String: Bool])?["preserve"], true)
        XCTAssertEqual((json["connections"] as? [[String: Any]])?.first?["futureProfileField"] as? String, "preserve")
        let workbench = try JSONDecoder().decode(WorkbenchConfiguration.self, from: Data(contentsOf: paths.directory.appendingPathComponent("workbench.json")))
        XCTAssertEqual(workbench.templates?.first?.identityFile, migrated.identityFile)
        for relative in ["Session Logs/test.log", "future/data.bin", "workspaces.json"] {
            XCTAssertEqual(try Data(contentsOf: paths.directory.appendingPathComponent(relative)), try Data(contentsOf: paths.legacyDirectory.appendingPathComponent(relative)))
        }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: migrated.identityFile)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: paths.keys.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        withExtendedLifetime(lease) {}
    }
    func testExternalKeyAndUserTextAreNotRewritten() throws {
        let paths = try paths(); var profile = try seed(paths)
        profile.identityFile = paths.support.appendingPathComponent("external/key").path
        profile.notes = paths.legacyDirectory.path
        var catalog = Catalog(); catalog.connections = [profile]
        catalog.commands = [QuickCommand(name: "命令", text: "echo " + paths.legacyDirectory.path)]
        try CatalogFile(url: paths.legacyDirectory.appendingPathComponent("catalog.json")).save(catalog)
        let lease = try DocklarkDataMigration.prepare(paths: paths), result = try CatalogFile(url: paths.catalog).load()
        XCTAssertEqual(result.connections, catalog.connections); XCTAssertEqual(result.commands, catalog.commands)
        withExtendedLifetime(lease) {}
    }
    func testExistingUnmarkedDestinationAndInvalidMarkerAreNeverOverwritten() throws {
        let paths = try paths(); _ = try seed(paths)
        let target = paths.directory.appendingPathComponent("catalog.json")
        try write("existing destination", to: target)
        XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "existing destination")
        try write("{}", to: paths.directory.appendingPathComponent(DocklarkDataMigration.markerName))
        XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "existing destination")
    }
    func testRepeatedLaunchUsesNewDataAndKeepsOldAndNewMutualExclusion() throws {
        let paths = try paths(); _ = try seed(paths)
        var first: DocklarkDataLease? = try DocklarkDataMigration.prepare(paths: paths)
        XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths))
        for root in [paths.legacyDirectory, paths.directory] {
            XCTAssertThrowsError(try CatalogLock(url: root.appendingPathComponent("application.lock")))
        }
        XCTAssertThrowsError(try CatalogLock(url: paths.legacyDirectory.appendingPathComponent("catalog.lock")))
        var updated = try CatalogFile(url: paths.catalog).load(); updated.connections[0].name = "新数据"
        try CatalogFile(url: paths.catalog).save(updated)
        withExtendedLifetime(first) {}; first = nil
        let second = try DocklarkDataMigration.prepare(paths: paths)
        XCTAssertFalse(second.migrated); XCTAssertEqual(try CatalogFile(url: paths.catalog).load().connections.first?.name, "新数据")
        XCTAssertEqual(try CatalogFile(url: paths.legacyDirectory.appendingPathComponent("catalog.json")).load().connections.first?.name, "迁移测试")
        withExtendedLifetime(second) {}
    }
    func testInterruptedCopyRetriesAndLeavesUnrelatedStagingDirectoriesAlone() throws {
        let paths = try paths(); _ = try seed(paths)
        let unrelated = paths.support.appendingPathComponent(".docklark-migration-unowned/keep")
        try write("keep", to: unrelated)
        XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths) { phase in
            if case .beforePublish = phase { throw CocoaError(.fileWriteNoPermission) }
        })
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.directory.path))
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "keep")
        let lease = try DocklarkDataMigration.prepare(paths: paths)
        XCTAssertTrue(lease.migrated); withExtendedLifetime(lease) {}
    }
    func testCorruptConfigurationAndMissingManagedKeyAbortBeforeActivation() throws {
        for name in ["catalog.json", "workbench.json", "workspaces.json"] {
            let paths = try paths(); _ = try seed(paths)
            try write("not JSON", to: paths.legacyDirectory.appendingPathComponent(name))
            XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.directory.path))
        }
        let paths = try paths(), profile = try seed(paths)
        try FileManager.default.removeItem(atPath: profile.identityFile)
        XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.directory.path))
    }
    func testRootAndNestedSymlinksAreRejectedWithoutFollowingThem() throws {
        for rootLink in [false, true] {
            let paths = try paths(), external = paths.support.appendingPathComponent("external/keep")
            try write("untouched", to: external)
            if rootLink {
                try FileManager.default.createSymbolicLink(at: paths.legacyDirectory, withDestinationURL: external.deletingLastPathComponent())
            } else {
                _ = try seed(paths)
                try FileManager.default.createSymbolicLink(at: paths.legacyDirectory.appendingPathComponent("escape"), withDestinationURL: external)
            }
            XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.directory.path))
            XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "untouched")
        }
    }
    func testLegacyCatalogLockPreventsCopyAndTargetAppearingAtPublishIsPreserved() throws {
        let paths = try paths(); _ = try seed(paths)
        var lock: CatalogLock? = try CatalogLock(url: paths.legacyDirectory.appendingPathComponent("catalog.lock"))
        XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths))
        withExtendedLifetime(lock) {}; lock = nil
        XCTAssertThrowsError(try DocklarkDataMigration.prepare(paths: paths) { phase in
            if case .beforePublish = phase { try self.write("keep", to: paths.directory.appendingPathComponent("appeared")) }
        })
        XCTAssertEqual(try String(contentsOf: paths.directory.appendingPathComponent("appeared"), encoding: .utf8), "keep")
    }
}
