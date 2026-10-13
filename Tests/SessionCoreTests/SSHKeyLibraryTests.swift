import Foundation
import XCTest
@testable import SessionCore

final class SSHKeyLibraryTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
    func testEncryptedGenerationImportAndPermissions() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { throw XCTSkip("系统未安装 ssh-keygen") }
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let library = SSHKeyLibrary(directory: root.appendingPathComponent("Keys")), secret = " Test-口令 $'🙂 "
        let key = try library.generate(name: "测试密钥", algorithm: .ed25519, comment: "test", passphrase: secret)
        XCTAssertTrue(key.hasPrivateKey); XCTAssertTrue(key.fingerprint.contains("SHA256:"))
        XCTAssertTrue(try library.publicKey(key).hasPrefix("ssh-ed25519 "))
        let privateData = try library.privateKeyData(key)
        XCTAssertFalse(String(decoding: privateData, as: UTF8.self).contains(secret))
        let permissions = try FileManager.default.attributesOfItem(atPath: library.privateKeyURL(key).path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let imported = try library.importKey(from: library.privateKeyURL(key), name: "导入", privateKey: true, passphrase: secret)
        XCTAssertEqual(try library.privateKeyData(imported), privateData)
        XCTAssertEqual(try library.publicKey(key).split(separator: " ").prefix(2), try library.publicKey(imported).split(separator: " ").prefix(2))
        XCTAssertThrowsError(try library.importKey(from: library.privateKeyURL(key), name: "错误口令", privateKey: true, passphrase: "wrong"))
        XCTAssertEqual(try library.records().count, 2)
        for record in try library.records() {
            let metadata = library.privateKeyURL(record).deletingLastPathComponent().appendingPathComponent("metadata.json")
            XCTAssertFalse(try String(contentsOf: metadata, encoding: .utf8).contains(secret))
        }
    }
    func testAllSupportedAlgorithmsGenerateValidPublicKeys() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { throw XCTSkip("系统未安装 ssh-keygen") }
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let library = SSHKeyLibrary(directory: root.appendingPathComponent("Keys"))
        for algorithm in SSHKeyLibrary.Algorithm.allCases {
            let key = try library.generate(name: algorithm.rawValue, algorithm: algorithm, comment: "test", passphrase: "test passphrase")
            XCTAssertTrue(key.fingerprint.contains("SHA256:"), algorithm.rawValue)
        }
        XCTAssertEqual(try library.records().count, SSHKeyLibrary.Algorithm.allCases.count)
    }
    func testPublicImportAndReferencedPrivateKeyDeletionGuard() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { throw XCTSkip("系统未安装 ssh-keygen") }
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let library = SSHKeyLibrary(directory: root.appendingPathComponent("Keys"))
        let key = try library.generate(name: "源", algorithm: .ed25519, comment: "test", passphrase: "")
        let url = root.appendingPathComponent("key.pub"); try Data(library.publicKey(key).utf8).write(to: url)
        let publicOnly = try library.importKey(from: url, name: "公钥", privateKey: false)
        XCTAssertFalse(publicOnly.hasPrivateKey); XCTAssertThrowsError(try library.privateKeyData(publicOnly))
        XCTAssertThrowsError(try library.remove(key, referencedPaths: [library.privateKeyURL(key).path]))
        try library.remove(publicOnly, referencedPaths: []); XCTAssertEqual(try library.records().count, 1)
        try library.remove(key, referencedPaths: []); XCTAssertTrue(try library.records().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
    func testInvalidImportNeverPublishesPartialKey() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let library = SSHKeyLibrary(directory: root.appendingPathComponent("Keys")), invalid = root.appendingPathComponent("invalid")
        try Data("not a key".utf8).write(to: invalid)
        XCTAssertThrowsError(try library.importKey(from: invalid, name: "测试", privateKey: true))
        XCTAssertTrue(try library.records().isEmpty)
        XCTAssertEqual(try String(contentsOf: invalid, encoding: .utf8), "not a key")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.directory.path).isEmpty)
    }
    func testRejectsControlCharactersAndSymlinkInput() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let library = SSHKeyLibrary(directory: root.appendingPathComponent("Keys"))
        XCTAssertThrowsError(try library.generate(name: "a\n", algorithm: .ed25519, comment: "", passphrase: ""))
        XCTAssertThrowsError(try library.generate(name: "a", algorithm: .ed25519, comment: "", passphrase: "x\n"))
        let source = root.appendingPathComponent("source"), link = root.appendingPathComponent("link")
        try Data("test".utf8).write(to: source); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try SSHKeyLibrary.readRegularFile(link, maximumBytes: 1024))
        XCTAssertThrowsError(try SSHKeyLibrary.readRegularFile(source, maximumBytes: 2))
        XCTAssertThrowsError(try SSHKeyLibrary.readRegularFile(root, maximumBytes: 1024))
    }
    func testSafeExportNeverOverwritesOrFollowsLinks() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("key"), data = Data("sensitive-test".utf8)
        try SSHKeyLibrary.exportData(data, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), data)
        let permissions = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        XCTAssertThrowsError(try SSHKeyLibrary.exportData(Data("overwrite".utf8), to: destination))
        let link = root.appendingPathComponent("link"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
        XCTAssertThrowsError(try SSHKeyLibrary.exportData(Data("overwrite".utf8), to: link))
        XCTAssertEqual(try Data(contentsOf: destination), data)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".docklark-export-") })
    }
}
