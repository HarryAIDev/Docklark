import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class DataMigrationSSHTests: XCTestCase {
    func testMigratedManagedPrivateKeyStillAuthenticatesToIsolatedSSHServer() async throws {
        let f = try TerminalFixture(); addTeardownBlock { await f.cleanup() }
        let port = try f.startServer(forceCommand: false)
        let paths = DocklarkDataPaths(support: f.directory.appendingPathComponent("Application Support"))
        let library = SSHKeyLibrary(directory: paths.legacyDirectory.appendingPathComponent("Keys"))
        let record = try library.importKey(from: f.directory.appendingPathComponent("identity"), name: "Migration fixture", privateKey: true)
        let profile = ConnectionProfile(name: "Migration fixture", host: "127.0.0.1", port: port, username: NSUserName(),
            identityFile: library.privateKeyURL(record).path, authentication: .privateKey)
        var catalog = Catalog(); catalog.connections = [profile]
        try CatalogFile(url: paths.legacyDirectory.appendingPathComponent("catalog.json")).save(catalog)
        let lease = try DocklarkDataMigration.prepare(paths: paths)
        let migrated = try XCTUnwrap(CatalogFile(url: paths.catalog).load().connections.first)
        XCTAssertEqual(migrated.id, profile.id); XCTAssertEqual(migrated.credentialAccount, profile.credentialAccount)
        XCTAssertTrue(migrated.identityFile.hasPrefix(paths.keys.path + "/"))
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-F", "/dev/null", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=" + f.directory.appendingPathComponent("migration-known-hosts").path,
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "IdentitiesOnly=yes", "-i", migrated.identityFile,
            "-p", String(port), NSUserName() + "@127.0.0.1", "printf migrated-key-ok"]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        try await Task.sleep(for: .milliseconds(180)); try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0); XCTAssertEqual(String(decoding: data, as: UTF8.self), "migrated-key-ok")
        XCTAssertEqual(try CatalogFile(url: paths.legacyDirectory.appendingPathComponent("catalog.json")).load().connections.first?.identityFile, profile.identityFile)
        withExtendedLifetime(lease) {}
    }
}
