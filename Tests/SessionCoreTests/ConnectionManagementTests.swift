import Foundation
import XCTest
@testable import SessionCore

final class ConnectionManagementTests: XCTestCase {
    private func profile(group: String = "默认") -> ConnectionProfile {
        ConnectionProfile(name: "测试连接", host: "example.test", username: "operator", group: group)
    }
    func testLegacyCatalogStillDecodesWithAbsentNewFields() throws {
        let original = """
        {"schemaVersion":1,"connections":[{"id":"00000000-0000-0000-0000-000000000001","name":"旧连接","kind":"direct","host":"example.test","port":22,"username":"operator","identityFile":"","group":"默认","favorite":true}],"commands":[]}
        """
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(original.utf8))
        try catalog.validate(); XCTAssertTrue(catalog.connectionFolders.isEmpty)
        XCTAssertNil(catalog.connections[0].sshOptions); XCTAssertNil(catalog.connections[0].notes)
        XCTAssertEqual(catalog.connections[0].authenticationMethod, .interactive)
    }
    func testEmptyNestedFoldersPersist() throws {
        var catalog = Catalog(); try catalog.addConnectionFolder("正式环境/华为云")
        let restored = try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(catalog))
        XCTAssertEqual(restored.connectionFolders, ["正式环境", "正式环境/华为云"])
        XCTAssertTrue(restored.connections.isEmpty)
    }
    func testLegacyGroupsAreVisibleWithoutMigrationWrite() {
        var catalog = Catalog(); catalog.connections = [profile(group: "测试/集群")]
        XCTAssertTrue(catalog.allConnectionFolders.contains("测试")); XCTAssertTrue(catalog.allConnectionFolders.contains("测试/集群"))
        XCTAssertTrue(catalog.connectionFolders.isEmpty)
    }
    func testFolderPathValidation() {
        for path in ["", "/a", "a/", "a//b", "a/../b", "a/./b", " a", "a/ b", "a\n", String(repeating: "a/", count: 17) + "b"] {
            XCTAssertThrowsError(try ConnectionFolder.validate(path), path)
        }
        XCTAssertNoThrow(try ConnectionFolder.validate("正式环境/集群一"))
    }
    func testRenameChangesDescendantsOnly() throws {
        var catalog = Catalog(); catalog.connections = [profile(group: "prod/db"), profile(group: "production")]
        try catalog.addConnectionFolder("prod/empty")
        let id = catalog.connections[0].id
        try catalog.renameConnectionFolder("prod", to: "cloud/prod")
        XCTAssertEqual(catalog.connections[0].group, "cloud/prod/db"); XCTAssertEqual(catalog.connections[0].id, id)
        XCTAssertEqual(catalog.connections[1].group, "production")
        XCTAssertTrue(catalog.allConnectionFolders.contains("cloud/prod/empty"))
        XCTAssertFalse(catalog.allConnectionFolders.contains("prod"))
    }
    func testRenameCollisionAndSelfMovesAreAtomic() throws {
        var catalog = Catalog(); try catalog.addConnectionFolder("a/b"); try catalog.addConnectionFolder("x")
        let before = catalog
        XCTAssertThrowsError(try catalog.renameConnectionFolder("a", to: "x")); XCTAssertEqual(before, catalog)
        XCTAssertThrowsError(try catalog.renameConnectionFolder("a", to: "a/b/c")); XCTAssertEqual(before, catalog)
    }
    func testDeleteFolderPreservesConnections() throws {
        var catalog = Catalog(); catalog.connections = [profile(group: "a/b/c")]; try catalog.addConnectionFolder("a/b/empty")
        let id = catalog.connections[0].id
        try catalog.removeConnectionFolder("a/b")
        XCTAssertEqual(catalog.connections.count, 1); XCTAssertEqual(catalog.connections[0].id, id)
        XCTAssertEqual(catalog.connections[0].group, "a"); XCTAssertFalse(catalog.allConnectionFolders.contains("a/b/empty"))
        XCTAssertThrowsError(try catalog.removeConnectionFolder("默认"))
    }
    func testBatchMoveAndBoundaryFiltering() throws {
        var catalog = Catalog(); catalog.connections = [profile(), profile(group: "a")]
        try catalog.moveConnections(Set(catalog.connections.map(\.id)), to: "cloud/test")
        XCTAssertEqual(Set(catalog.connections.map(\.group)), ["cloud/test"])
        XCTAssertTrue(ConnectionFolder.contains("cloud/test/db", in: "cloud/test"))
        XCTAssertFalse(ConnectionFolder.contains("cloud/testing", in: "cloud/test"))
    }
    func testNotesSearchAndControlCharacterRejection() throws {
        var value = profile(); value.notes = "数据库\n维护窗口"
        XCTAssertTrue(value.matches("维护")); XCTAssertNoThrow(try value.validate())
        value.notes = "隐藏\u{1b}字符"; XCTAssertThrowsError(try value.validate())
    }
    func testDefaultSSHOptionsAndSafetyRemain() throws {
        let config = try profile().configuration(), args = config.arguments
        for value in ["StrictHostKeyChecking=ask", "ForwardAgent=no", "PermitLocalCommand=no", "ClearAllForwardings=yes", "ConnectTimeout=15", "ServerAliveInterval=30"] { XCTAssertTrue(args.contains(value), value) }
        XCTAssertEqual(Array(args.suffix(1)), ["example.test"])
    }
    func testOptionsAreAppliedAsSeparateArguments() throws {
        var options = ConnectionOptions(); options.connectTimeout = 45; options.keepAliveInterval = 0; options.keepAliveCount = 5; options.compression = true
        options.forwards = [SSHPortForward(kind: .local, listenPort: 15432, destinationHost: "db.internal", destinationPort: 5432),
            SSHPortForward(kind: .remote, listenPort: 18080, destinationHost: "::1", destinationPort: 8080), SSHPortForward(kind: .dynamic, listenPort: 1080)]
        var value = profile(); value.sshOptions = options
        let args = try value.configuration().arguments
        for argument in ["ConnectTimeout=45", "ServerAliveInterval=0", "ServerAliveCountMax=5", "Compression=yes", "ClearAllForwardings=no", "ExitOnForwardFailure=yes",
                         "127.0.0.1:15432:db.internal:5432", "127.0.0.1:18080:[::1]:8080", "127.0.0.1:1080"] { XCTAssertTrue(args.contains(argument), argument) }
        XCTAssertEqual(args.last, "example.test")
        XCTAssertEqual(try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(value)), value)
    }
    func testInvalidForwardsRejected() {
        for target in ["-oProxyCommand=x", "db;touch /tmp/pwn", "db\n", " db", "user@host"] {
            XCTAssertThrowsError(try SSHPortForward(kind: .local, listenPort: 8080, destinationHost: target).validate())
        }
        XCTAssertThrowsError(try SSHPortForward(kind: .local, listenPort: 80).validate())
        var options = ConnectionOptions(); options.forwards = [.init(kind: .local, listenPort: 8080), .init(kind: .dynamic, listenPort: 8080)]
        XCTAssertThrowsError(try options.validate())
        options.forwards = [.init(kind: .local, listenPort: 8080), .init(kind: .remote, listenPort: 8080)]; XCTAssertNoThrow(try options.validate())
        options.connectTimeout = -1; XCTAssertThrowsError(try options.validate())
    }
    func testArchiveDoesNotExportLocalCredentialsAndDoesNotOverwrite() throws {
        var catalog = Catalog(), source = profile()
        source.authentication = .privateKey; source.identityFile = "/private/secret/identity"
        catalog.connections = [source]
        let data = try ConnectionArchive(catalog: catalog).encoded(), text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("/private/secret/identity"))
        let archive = try ConnectionArchive.decode(data), imported = try archive.appending(to: catalog)
        XCTAssertEqual(imported.connections[0], source); XCTAssertEqual(imported.connections.count, 2)
        XCTAssertNotEqual(imported.connections[1].id, source.id); XCTAssertEqual(imported.connections[1].authenticationMethod, .interactive)
        XCTAssertTrue(imported.connections[1].identityFile.isEmpty)
    }
    func testImportAlsoSanitizesUntrustedAuthenticationFields() throws {
        var catalog = Catalog(); catalog.connections = [profile()]
        var archive = ConnectionArchive(catalog: catalog)
        archive.connections[0].identityFile = "/some/local/key"; archive.connections[0].authentication = .privateKey
        let value = try archive.appending(to: Catalog())
        XCTAssertEqual(value.connections[0].authenticationMethod, .interactive); XCTAssertTrue(value.connections[0].identityFile.isEmpty)
        archive.version = 9; XCTAssertThrowsError(try ConnectionArchive.decode(archive.encoded()))
    }
    func testImportedPaletteCollisionGetsNewID() throws {
        var catalog = Catalog(); let palette = TerminalPalette.builtIns[0].copied(name: "测试")
        catalog.terminalPalettes = [palette]; var connection = profile(); connection.terminalPaletteID = palette.id; catalog.connections = [connection]
        var archive = ConnectionArchive(catalog: catalog); archive.palettes[0].background = 0x222222
        let result = try archive.appending(to: catalog)
        XCTAssertEqual(result.terminalPalettes.count, 2); XCTAssertNotEqual(result.connections[1].terminalPaletteID, palette.id)
        XCTAssertEqual(result.connections[0].terminalPaletteID, palette.id)
    }
    func testImportIDMappingMatchesNewConnectionsAndKeepsExistingIDs() throws {
        var catalog = Catalog(); catalog.connections = [profile(), profile()]
        let archive = ConnectionArchive(catalog: catalog)
        let imported = try archive.appendingWithIDMapping(to: catalog)
        XCTAssertEqual(imported.catalog.connections.prefix(2), catalog.connections[...])
        for (source, copy) in zip(catalog.connections, imported.catalog.connections.dropFirst(2)) {
            XCTAssertEqual(imported.connectionIDs[source.id], copy.id)
            XCTAssertNotEqual(source.id, copy.id)
        }
        var duplicate = archive; duplicate.connections.append(archive.connections[0])
        XCTAssertThrowsError(try duplicate.appendingWithIDMapping(to: catalog))
    }
}
