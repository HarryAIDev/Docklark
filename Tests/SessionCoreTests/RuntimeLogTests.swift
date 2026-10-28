import Foundation
import XCTest
@testable import SessionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class RuntimeLogTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkLogTests-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func entries(_ data: Data) throws -> [[String: Any]] {
        try String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.first == "{" }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }
    func testConcurrentWritesRemainValidJSONAndPrivate() throws {
        let root = try directory(), logger = RuntimeLog()
        try logger.start(directory: root); defer { logger.stop() }
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            logger.record(.info, "test", "operation", fields: ["index": String(index)])
        }
        XCTAssertEqual(try entries(logger.snapshot()).count, 200)
        XCTAssertNil(logger.lastError)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber
        let current = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.lastPathComponent.contains("_current") })
        let fileMode = try FileManager.default.attributesOfItem(atPath: current.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(directoryMode?.intValue, 0o700); XCTAssertEqual(fileMode?.intValue, 0o600)
    }
    func testRotationIsBoundedAndLeavesUnrelatedFilesAlone() throws {
        let root = try directory(), logger = RuntimeLog(maximumBytes: 4096, archives: 2)
        try logger.start(directory: root); defer { logger.stop() }
        let unrelated = root.appendingPathComponent("catalog.json")
        try Data("not-a-log".utf8).write(to: unrelated)
        for index in 0..<200 { logger.record(.info, "test", "step", fields: ["index": String(index), "detail": String(repeating: "x", count: 240)]) }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "log" }.count, 3)
        for file in files where file.pathExtension == "log" {
            XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 4096)
        }
        let snapshot = try logger.snapshot()
        XCTAssertFalse(String(decoding: snapshot, as: UTF8.self).contains("not-a-log"))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("not-a-log".utf8))
        XCTAssertFalse(try entries(snapshot).isEmpty)
    }
    func testSensitiveFieldsAndRemoteDiagnosticTextAreNotPersisted() throws {
        let root = try directory(), logger = RuntimeLog()
        try logger.start(directory: root); defer { logger.stop() }
        let secret = "fake-sensitive-credential-123"
        logger.record(.error, "test", "failed", fields: ["password": secret, "private_key": secret,
            "command": secret, "stderr": secret, "token": secret, "username": secret,
            "ssh_diagnostic": RuntimeLog.sshDiagnostic(Data("Permission denied: \(secret)".utf8))])
        let data = try logger.snapshot(), text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains(secret)); XCTAssertTrue(text.contains("permission_denied"))
        XCTAssertEqual(try entries(data).count, 1)
        XCTAssertEqual(RuntimeLog.sshDiagnostic(Data(secret.utf8)), "unclassified")
        let error = NSError(domain: "test.error", code: 7, userInfo: [NSLocalizedDescriptionKey: secret])
        XCTAssertEqual(RuntimeLog.errorFields(error), ["error_domain": "test.error", "error_code": "7"])
    }
    func testRepeatedFailuresAreSummarized() throws {
        let logger = RuntimeLog(); try logger.start(directory: directory()); defer { logger.stop() }
        for _ in 0..<10 { logger.record(.error, "test", "failed", throttleKey: "same") }
        logger.record(.error, "test", "failed", throttleKey: "same", interval: 0)
        let records = try entries(logger.snapshot())
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual((records.last?["fields"] as? [String: String])?["suppressed"], "9")
    }
    func testExportOnlyManagedLogsAndRejectsSourceDirectory() throws {
        let root = try directory(), destinationRoot = try directory(), logger = RuntimeLog()
        try logger.start(directory: root); defer { logger.stop() }
        logger.record(.info, "test", "exportable")
        let destination = destinationRoot.appendingPathComponent("diagnostics.log")
        try logger.export(to: destination)
        XCTAssertEqual(try entries(Data(contentsOf: destination)).count, 1)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertThrowsError(try logger.export(to: root.appendingPathComponent("runtime.log")))
    }
    func testSymlinkAndHardLinkDestinationsFailClosed() throws {
        for hardLink in [false, true] {
            let root = try directory(), victim = try directory().appendingPathComponent("victim"), logger = RuntimeLog()
            try Data("unchanged".utf8).write(to: victim)
            let destination = root.appendingPathComponent("runtime.log")
            if hardLink { try FileManager.default.linkItem(at: victim, to: destination) }
            else { try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: victim) }
            try logger.start(directory: root); defer { logger.stop() }
            logger.record(.info, "test", "must_not_write")
            XCTAssertNotNil(logger.lastError)
            XCTAssertThrowsError(try logger.snapshot())
            XCTAssertEqual(try Data(contentsOf: victim), Data("unchanged".utf8))
        }
    }
    func testFIFOIsRejectedWithoutBlocking() throws {
        let root = try directory(), logger = RuntimeLog()
        XCTAssertEqual(mkfifo(root.appendingPathComponent("runtime.log").path, 0o600), 0)
        try logger.start(directory: root); defer { logger.stop() }
        let start = ProcessInfo.processInfo.systemUptime
        logger.record(.info, "test", "must_not_block")
        XCTAssertNotNil(logger.lastError); XCTAssertThrowsError(try logger.snapshot())
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
    }
    func testSingleWriterLeaseAndStop() throws {
        let root = try directory(), first = RuntimeLog(), second = RuntimeLog()
        try first.start(directory: root)
        XCTAssertThrowsError(try second.start(directory: root))
        first.stop(); try second.start(directory: root); defer { second.stop() }
        first.record(.info, "test", "ignored_after_stop")
        second.record(.info, "test", "second_writer")
        XCTAssertEqual(try entries(second.snapshot()).count, 1)
    }
    func testHelpMenuIncludesBothLogActionsWithoutShortcutCollisions() {
        let entries = WorkspaceMenuSection.help.entries
        XCTAssertTrue(entries.contains(.command(.openLogs))); XCTAssertTrue(entries.contains(.command(.exportLogs)))
        let shortcuts = WorkspaceMenuCommand.allCases.compactMap(\.shortcut)
        XCTAssertEqual(Set(shortcuts).count, shortcuts.count)
    }
}
