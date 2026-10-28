import Foundation
import XCTest
@testable import SessionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class RuntimeLogRangeTests: XCTestCase {
    private final class Clock {
        var date = ISO8601DateFormatter().date(from: "2026-10-28T12:01:01Z")!
    }
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func logger(_ clock: Clock, archives: Int = 4, zone: TimeZone = TimeZone(identifier: "Asia/Shanghai")!) -> RuntimeLog {
        RuntimeLog(maximumBytes: 4096, archives: archives, now: { clock.date }, timeZone: zone)
    }
    private func logs(_ root: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "log" }
    }
    private func legacy(_ name: String, in root: URL, first: String, last: String, torn: Bool = false) throws -> Data {
        var data = Data(("{\"time\":\"\(first)\",\"event\":\"first\"}\n" +
                         "{\"time\":\"\(last)\",\"event\":\"last\"}\n").utf8)
        if torn { data.append(Data("{\"time\":\"incomplete".utf8)) }
        try data.write(to: root.appendingPathComponent(name))
        return data
    }
    private func records(_ data: Data) -> [[String: Any]] {
        data.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
    }
    func testCurrentNameIsStableAndStopUsesActualFirstAndLastRecordTimes() throws {
        let root = try directory(), clock = Clock(), log = logger(clock)
        try log.start(directory: root)
        log.record(.info, "test", "first")
        clock.date += 124
        log.record(.info, "test", "last")
        XCTAssertEqual(try logs(root).map(\.lastPathComponent), ["runtime.20261028-20-01-01_current.log"])
        clock.date += 3600 // Closing time must not pretend to be a log record.
        log.stop()
        let file = try XCTUnwrap(logs(root).first)
        XCTAssertEqual(file.lastPathComponent, "runtime.20261028-20-01-01_20261028-20-03-05.log")
        XCTAssertEqual(records(try Data(contentsOf: file)).compactMap { $0["time"] as? String },
                       ["2026-10-28T12:01:01.000Z", "2026-10-28T12:03:05.000Z"])
    }
    func testRotationSameSecondNeverOverwritesOrPrunesNewestSegment() throws {
        let root = try directory(), clock = Clock(), log = logger(clock, archives: 2)
        try log.start(directory: root)
        for index in 0..<200 { log.record(.info, "test", "record", fields: ["index": "\(index)", "detail": String(repeating: "a", count: 300)]) }
        XCTAssertNil(log.lastError)
        XCTAssertEqual(try logs(root).count, 3)
        let before = records(try log.snapshot()).compactMap { ($0["fields"] as? [String: String])?["index"].flatMap(Int.init) }
        XCTAssertEqual(before.last, 199)
        XCTAssertEqual(before, before.sorted()); XCTAssertEqual(Set(before).count, before.count)
        log.stop()
        let after = try logs(root)
        XCTAssertEqual(after.count, 3); XCTAssertFalse(after.contains { $0.lastPathComponent.contains("_current") })
        for file in after { XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 4096) }
        let next = logger(clock, archives: 2); try next.start(directory: root); defer { next.stop() }
        next.record(.info, "test", "next-run")
        XCTAssertNil(next.lastError); XCTAssertEqual(try logs(root).count, 3)
        XCTAssertEqual(records(try next.snapshot()).last?["event"] as? String, "next-run")
    }
    func testLegacyAndCrashedCurrentMigrateWithoutChangingContents() throws {
        let root = try directory(), clock = Clock()
        let old = try legacy("runtime.1.log", in: root, first: "2026-10-28T11:59:00.100Z", last: "2026-10-28T12:00:00.200Z")
        let latest = try legacy("runtime.log", in: root, first: "2026-10-28T12:00:00.201Z", last: "2026-10-28T12:01:00.999Z", torn: true)
        let crashed = try legacy("runtime.20261028-20-01-01_current.log", in: root, first: "2026-10-28T12:01:01.000Z", last: "2026-10-28T12:01:02.000Z")
        let log = logger(clock); try log.start(directory: root); defer { log.stop() }
        XCTAssertNil(log.lastError)
        let all = try logs(root)
        XCTAssertEqual(Set(all.map(\.lastPathComponent)), [
            "runtime.20261028-19-59-00_20261028-20-00-00.log",
            "runtime.20261028-20-00-00_20261028-20-01-00.log",
            "runtime.20261028-20-01-01_20261028-20-01-02.log"])
        XCTAssertEqual(Set(try all.map { try Data(contentsOf: $0) }), Set([old, latest, crashed]))
        let exported = String(decoding: try log.snapshot(), as: UTF8.self)
        XCTAssertTrue(exported.contains("incomplete"))
        log.record(.info, "test", "new")
        XCTAssertEqual(try logs(root).filter { $0.lastPathComponent.contains("_current") }.count, 1)
    }
    func testUnparseableLegacyIsRetainedExportedAndNeverPruned() throws {
        let root = try directory(), clock = Clock(), unknown = Data("damaged-log\n".utf8)
        try unknown.write(to: root.appendingPathComponent("runtime.4.log"))
        let log = logger(clock, archives: 2); try log.start(directory: root); defer { log.stop() }
        for _ in 0..<100 { log.record(.info, "test", "rotate", fields: ["detail": String(repeating: "a", count: 300)]); clock.date += 1 }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("runtime.4.log")), unknown)
        XCTAssertTrue(String(decoding: try log.snapshot(), as: UTF8.self).contains("damaged-log"))
        XCTAssertEqual(try logs(root).count, 3); XCTAssertNil(log.lastError)
    }
    func testFullUnparseableInventoryFailsStorageWithoutDeletingEvidence() throws {
        let root = try directory(), clock = Clock()
        for name in ["runtime.log", "runtime.1.log", "runtime.2.log"] { try Data("unknown".utf8).write(to: root.appendingPathComponent(name)) }
        let log = logger(clock, archives: 2); try log.start(directory: root); defer { log.stop() }
        log.record(.info, "test", "cannot-fit")
        XCTAssertNotNil(log.lastError); XCTAssertEqual(try logs(root).count, 3)
        XCTAssertTrue(String(decoding: try log.snapshot(), as: UTF8.self).contains("unknown"))
    }
    func testOnlyManagedNamesAreMigratedExportedAndPruned() throws {
        let root = try directory(), clock = Clock(), log = logger(clock, archives: 1)
        for name in ["unrelated.log", "runtime.backup.log", "runtime.99.log", "runtime.20261028-20-01-01_current.log.backup"] {
            try Data("outside-managed-logs".utf8).write(to: root.appendingPathComponent(name))
        }
        try log.start(directory: root); defer { log.stop() }
        for _ in 0..<50 { log.record(.info, "test", "rotate", fields: ["detail": String(repeating: "a", count: 300)]) }
        XCTAssertNil(log.lastError)
        XCTAssertFalse(String(decoding: try log.snapshot(), as: UTF8.self).contains("outside-managed-logs"))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("unrelated.log")), Data("outside-managed-logs".utf8))
    }
    func testTimezoneIsExplicitAndClockRollbackKeepsRecordOrderTimes() throws {
        let root = try directory(), clock = Clock(), log = logger(clock, zone: TimeZone(secondsFromGMT: 0)!)
        try log.start(directory: root)
        log.record(.info, "test", "first"); clock.date -= 2; log.record(.info, "test", "clock-adjusted")
        log.stop()
        XCTAssertEqual(try logs(root).map(\.lastPathComponent), ["runtime.20261028-12-01-01_20261028-12-00-59.log"])
    }
    func testNewNamedFilesRejectSymlinksHardlinksAndFIFOs() throws {
        for kind in 0..<3 {
            let root = try directory(), clock = Clock(), log = logger(clock)
            try log.start(directory: root); log.record(.info, "test", "first")
            let current = try XCTUnwrap(logs(root).first)
            try FileManager.default.removeItem(at: current)
            let victim = try directory().appendingPathComponent("victim")
            try Data("unchanged".utf8).write(to: victim)
            if kind == 0 { try FileManager.default.createSymbolicLink(at: current, withDestinationURL: victim) }
            else if kind == 1 { try FileManager.default.linkItem(at: victim, to: current) }
            else { XCTAssertEqual(mkfifo(current.path, 0o600), 0) }
            let start = ProcessInfo.processInfo.systemUptime
            log.record(.info, "test", "rejected")
            XCTAssertNotNil(log.lastError); XCTAssertThrowsError(try log.snapshot())
            log.stop()
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
            XCTAssertEqual(try Data(contentsOf: victim), Data("unchanged".utf8))
        }
    }
}
