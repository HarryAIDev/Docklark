import Foundation
import XCTest
@testable import SessionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class RuntimeLogLevelTests: XCTestCase {
    func testDefaultInfoFiltersDebugWithoutEvaluatingFields() throws {
        let fixture = try LogLevelFixture(); defer { fixture.close() }
        var evaluated = false
        func fields() -> [String: String] { evaluated = true; return ["value": "unused"] }
        fixture.logger.debug("test", "debug", fields: fields())
        fixture.logger.record(.debug, "test", "direct_debug")
        for level in [RuntimeLog.Level.info, .warning, .error] { fixture.logger.record(level, "test", "visible") }
        XCTAssertFalse(evaluated)
        XCTAssertEqual(try fixture.records().map { $0["level"] as? String }, ["info", "warning", "error"])
    }
    func testDebugIncludesAllLevelsAndDisablesRepeatSuppression() throws {
        let fixture = try LogLevelFixture(.debug); defer { fixture.close() }
        for _ in 0..<5 {
            for level in [RuntimeLog.Level.debug, .info, .warning, .error] {
                fixture.logger.record(level, "test", "repeat", throttleKey: level.rawValue)
            }
        }
        XCTAssertEqual(try fixture.records().count, 20)
    }
    func testInfoStillSummarizesPollingFailures() throws {
        let fixture = try LogLevelFixture(); defer { fixture.close() }
        for _ in 0..<10 { fixture.logger.record(.error, "test", "failed", throttleKey: "same") }
        fixture.logger.record(.error, "test", "failed", throttleKey: "same", interval: 0)
        let records = try fixture.records()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual((records[1]["fields"] as? [String: String])?["suppressed"], "9")
    }
    func testSwitchIsImmediateAndClearsOldSuppression() throws {
        let fixture = try LogLevelFixture(); defer { fixture.close() }
        fixture.logger.record(.error, "test", "failed", throttleKey: "same")
        fixture.logger.setVerbosity(.debug)
        fixture.logger.debug("test", "detail")
        fixture.logger.record(.error, "test", "failed", throttleKey: "same")
        fixture.logger.setVerbosity(.info)
        fixture.logger.debug("test", "hidden")
        fixture.logger.record(.error, "test", "failed", throttleKey: "same")
        let events = try fixture.records().compactMap { $0["event"] as? String }
        XCTAssertEqual(events.filter { $0 == "failed" }.count, 3)
        XCTAssertEqual(events.filter { $0 == "log_level_changed" }.count, 2)
        XCTAssertTrue(events.contains("detail")); XCTAssertFalse(events.contains("hidden"))
    }
    func testDebugFieldBuilderMayInspectLoggerWithoutDeadlock() throws {
        let fixture = try LogLevelFixture(.debug); defer { fixture.close() }
        fixture.logger.debug("test", "field_builder", fields: ["level": fixture.logger.verbosity.rawValue])
        XCTAssertEqual(try fixture.records().count, 1)
    }
    func testConcurrentDebugWritesHaveOrderedUniqueSequenceAndLocation() throws {
        let fixture = try LogLevelFixture(.debug); defer { fixture.close() }
        let logger = fixture.logger
        DispatchQueue.concurrentPerform(iterations: 300) { index in
            logger.debug("test", "concurrent", fields: ["index": String(index)], file: "test.swift", function: "work", line: 42)
        }
        let records = try fixture.records()
        XCTAssertEqual(records.count, 300)
        XCTAssertEqual(records.compactMap { ($0["sequence"] as? NSNumber)?.intValue }, Array(1...300))
        XCTAssertTrue(records.allSatisfy { ($0["source"] as? [String: String])?["line"] == "42" })
        XCTAssertTrue(records.allSatisfy { ($0["uptime_ms"] as? NSNumber)?.intValue ?? -1 >= 0 })
        XCTAssertNil(logger.lastError)
    }
    func testDebugKeepsRedactionAndJSONFraming() throws {
        let fixture = try LogLevelFixture(.debug); defer { fixture.close() }
        let secret = "FAKE-SECRET-DO-NOT-LOG"
        fixture.logger.debug("test", "newline\ninjection", fields: ["password": secret, "private_key": secret,
            "command": secret, "payload": secret, "environment": secret, "stderr": secret,
            "safe_count": "3\n4"])
        let snapshot = try fixture.logger.snapshot()
        XCTAssertFalse(String(decoding: snapshot, as: UTF8.self).contains(secret))
        XCTAssertEqual(try fixture.records().count, 1)
        XCTAssertEqual((try fixture.records()[0]["fields"] as? [String: String])?["password"], "<redacted>")
    }
    func testDetailedErrorsPreserveCodesNotMessagesPathsOrCredentials() {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES),
                                 userInfo: [NSLocalizedDescriptionKey: "FAKE-SECRET"])
        let error = NSError(domain: "test", code: 7, userInfo: [NSUnderlyingErrorKey: underlying,
            NSLocalizedDescriptionKey: "FAKE-SECRET", NSFilePathErrorKey: "/sensitive/filename"])
        let fields = RuntimeLog.detailedErrorFields(error)
        XCTAssertEqual(fields["underlying_1_error_code"], String(EACCES))
        XCTAssertNotNil(fields["underlying_1_system_reason"])
        XCTAssertFalse(fields.values.contains { $0.contains("FAKE-SECRET") || $0.contains("/sensitive/") })
        XCTAssertEqual(RuntimeLog.errorFields(error), ["error_domain": "test", "error_code": "7"])
    }
    func testDebugRotationAndExportRemainBoundedAndPrivate() throws {
        let fixture = try LogLevelFixture(.debug, maximumBytes: 4096); defer { fixture.close() }
        for index in 0..<100 {
            fixture.logger.debug("test", "rotating", fields: ["index": String(index), "detail": String(repeating: "x", count: 200)])
        }
        let files = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "log" }
        XCTAssertEqual(files.count, 3)
        for file in files { XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 4096) }
        let export = fixture.directory.deletingLastPathComponent().appendingPathComponent("export-\(UUID()).log")
        defer { try? FileManager.default.removeItem(at: export) }
        try fixture.logger.export(to: export)
        XCTAssertTrue(String(decoding: try Data(contentsOf: export), as: UTF8.self).contains("Log level: DEBUG"))
        let mode = try FileManager.default.attributesOfItem(atPath: export.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertThrowsError(try fixture.logger.export(to: fixture.directory.appendingPathComponent("runtime.log")))
    }
    func testDebugDoesNotFollowSymlinksOrHardLinks() throws {
        for hardLink in [false, true] {
            let fixture = try LogLevelFixture(.debug); defer { fixture.close() }
            let victim = fixture.directory.deletingLastPathComponent().appendingPathComponent("victim-\(UUID())")
            defer { try? FileManager.default.removeItem(at: victim) }
            try Data("unchanged".utf8).write(to: victim)
            let log = fixture.directory.appendingPathComponent("runtime.log")
            if hardLink { try FileManager.default.linkItem(at: victim, to: log) }
            else { try FileManager.default.createSymbolicLink(at: log, withDestinationURL: victim) }
            fixture.logger.debug("test", "unsafe")
            XCTAssertNotNil(fixture.logger.lastError)
            XCTAssertThrowsError(try fixture.logger.snapshot())
            XCTAssertEqual(try Data(contentsOf: victim), Data("unchanged".utf8))
        }
    }
    func testDebugRejectsFIFOWithoutBlocking() throws {
        let fixture = try LogLevelFixture(.debug); defer { fixture.close() }
        XCTAssertEqual(mkfifo(fixture.directory.appendingPathComponent("runtime.log").path, 0o600), 0)
        let start = ProcessInfo.processInfo.systemUptime
        fixture.logger.debug("test", "fifo")
        XCTAssertNotNil(fixture.logger.lastError)
        XCTAssertThrowsError(try fixture.logger.snapshot())
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
    }
    func testSingleWriterLeaseStillAppliesWithDebug() throws {
        let fixture = try LogLevelFixture(.debug); defer { fixture.close() }
        let second = RuntimeLog()
        XCTAssertThrowsError(try second.start(directory: fixture.directory))
        fixture.logger.stop(); try second.start(directory: fixture.directory); defer { second.stop() }
        XCTAssertNotNil(second.directoryURL)
    }
    func testTraceCorrelatesBeginStagesAndEnd() throws {
        let fixture = try LogLevelFixture(.debug); defer { fixture.close() }
        let trace = RuntimeTrace("test", "operation", fields: ["job": "42"], logger: fixture.logger)
        trace.event("ready"); trace.finish()
        let records = try fixture.records()
        XCTAssertEqual(records.compactMap { $0["event"] as? String }, ["operation.started", "operation.ready", "operation.completed"])
        XCTAssertEqual(Set(records.compactMap { ($0["fields"] as? [String: String])?["operation_id"] }), [trace.id])
    }
    func testTraceFailureIsNotLostInInfoMode() throws {
        let fixture = try LogLevelFixture(); defer { fixture.close() }
        let trace = RuntimeTrace("test", "operation", logger: fixture.logger)
        trace.fail(NSError(domain: "test", code: 3)); trace.finish()
        XCTAssertEqual(try fixture.records().count, 1)
        XCTAssertEqual(try fixture.records()[0]["level"] as? String, "error")
    }
    @MainActor
    func testPreferencePersistsAndAppliesWithoutRestart() throws {
        let suite = "Docklark.LogLevelTests.\(UUID())", logger = RuntimeLog()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = RuntimeLogPreferences(defaults: defaults, logger: logger)
        XCTAssertEqual(preferences.verbosity, .info)
        preferences.setVerbosity(.debug); XCTAssertTrue(logger.isDebugEnabled)
        let restored = RuntimeLogPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), logger: logger)
        XCTAssertEqual(restored.verbosity, .debug)
        logger.setVerbosity(.info); restored.apply(); XCTAssertTrue(logger.isDebugEnabled)
        preferences.setVerbosity(.info); XCTAssertFalse(logger.isDebugEnabled)
    }
    @MainActor
    func testInvalidPreferenceFallsBackToInfo() throws {
        let suite = "Docklark.InvalidLogLevelTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("invalid", forKey: RuntimeLogPreferences.storageKey)
        let logger = RuntimeLog(); logger.setVerbosity(.debug)
        RuntimeLogPreferences(defaults: defaults, logger: logger).apply()
        XCTAssertEqual(logger.verbosity, .info)
    }
    func testHelpExposesLevelMenuExactlyOnceAndKeepsCommands() {
        let entries = WorkspaceMenuSection.help.entries
        XCTAssertEqual(entries.filter { $0 == .submenu(.logLevel) }.count, 1)
        XCTAssertTrue(entries.contains(.command(.openLogs))); XCTAssertTrue(entries.contains(.command(.exportLogs)))
        let all = WorkspaceMenuSection.allCases.flatMap(\.entries)
        let submenus = all.compactMap { entry -> WorkspaceMenuSubmenu? in if case .submenu(let value) = entry { value } else { nil } }
        XCTAssertEqual(Set(submenus), Set(WorkspaceMenuSubmenu.allCases))
        XCTAssertEqual(submenus.count, Set(submenus).count)
        XCTAssertEqual(RuntimeLog.Verbosity.allCases.map(\.rawValue), ["info", "debug"])
    }
}

/// Local ownership + explicit defer avoids sending a non-Sendable test fixture through teardown callbacks.
private final class LogLevelFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkLogLevelTests-\(UUID())")
    let logger: RuntimeLog
    init(_ level: RuntimeLog.Verbosity = .info, maximumBytes: Int = 2 * 1024 * 1024) throws {
        logger = RuntimeLog(maximumBytes: maximumBytes, archives: 2)
        logger.setVerbosity(level); try logger.start(directory: directory)
    }
    func close() { logger.stop(); try? FileManager.default.removeItem(at: directory) }
    func records() throws -> [[String: Any]] {
        try String(decoding: logger.snapshot(), as: UTF8.self).split(separator: "\n").filter { $0.first == "{" }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }
}
