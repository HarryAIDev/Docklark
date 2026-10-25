import Foundation
import XCTest
@testable import SessionCore

final class WorkbenchFeatureTests: XCTestCase {
    func testLegacyCatalogAndRecentConnectionsDecodeWithoutWritingNewFields() throws {
        let data = Data(#"{"schemaVersion":1,"connections":[],"commands":[]}"#.utf8)
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        try catalog.validate()
        let recent = try JSONDecoder().decode(RecentConnections.self, from: Data(#"{"entries":[]}"#.utf8))
        XCTAssertNil(recent.lastUsed)
    }
    func testDecoderRetainsSplitUnicodeAndRemovesControlStrings() {
        var decoder = TerminalTextDecoder()
        let unicode = Array("中文".utf8)
        XCTAssertTrue(decoder.consume(Array(unicode.prefix(2))).isEmpty)
        let result = decoder.consume(Array(unicode.dropFirst(2)) + Array("\u{1b}[31m ERROR\u{1b}[0m\u{1b}]52;c;hidden\u{7}\n".utf8))
        XCTAssertEqual(result.filter(\.complete).map(\.text), ["中文 ERROR"])
        XCTAssertFalse(result.map(\.text).joined().contains("hidden"))
    }
    func testDecoderCarriageReturnAndBackspaceDoNotAppendStaleProgress() {
        var decoder = TerminalTextDecoder()
        let result = decoder.consume(Array("10%\r20%\r100%\nabc\u{8}d\n".utf8))
        XCTAssertEqual(result.filter(\.complete).map(\.text), ["100%", "abd"])
    }
    func testRuleValidationAndBoundedMatching() throws {
        var rule = TerminalTextRule(name: "failure", pattern: "error|failed")
        rule.regularExpression = true; try rule.validate()
        XCTAssertEqual(BoundedTextMatcher.ranges(try rule.compiled(), in: "ERROR failed").count, 2)
        rule.caseSensitive = true
        XCTAssertEqual(BoundedTextMatcher.ranges(try rule.compiled(), in: "ERROR failed").count, 1)
        rule.pattern = "["; XCTAssertThrowsError(try rule.validate())
        rule.pattern = "x"; rule.cooldown = .nan; XCTAssertThrowsError(try rule.validate())
        let expression = try NSRegularExpression(pattern: "x")
        XCTAssertEqual(BoundedTextMatcher.ranges(expression, in: String(repeating: "x", count: 5000), limit: 7).count, 7)
    }
    func testPathologicalRegexCanBeCancelledByMatchingBudget() throws {
        let expression = try NSRegularExpression(pattern: "^(a+)+$")
        let started = ProcessInfo.processInfo.systemUptime
        _ = BoundedTextMatcher.ranges(expression, in: String(repeating: "a", count: 3000) + "!", budget: 0.01)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1)
    }
    func testWorkflowWaitRequiresCurrentGenerationAndStopsAtDeadline() throws {
        let generation = UUID(), workflow = TerminalWorkflow(name: "deploy", steps: [.init(.waitText, "ready", timeout: 2), .init(.execute, "pwd")])
        try workflow.validate()
        var run = WorkflowExecution(workflow: workflow, generation: generation)
        run.begin(at: 10); run.wait()
        run.consume(.init(sessionID: UUID(), generation: UUID(), text: "ready", completeLine: true), at: 11)
        XCTAssertEqual(run.index, 0)
        run.consume(.init(sessionID: UUID(), generation: generation, text: "ready", completeLine: false), at: 11)
        XCTAssertEqual(run.index, 1)
        run.advance(at: 12); XCTAssertEqual(run.state, .completed)
        run = WorkflowExecution(workflow: workflow, generation: generation); run.begin(at: 10); run.wait(); run.tick(at: 12, generation: generation, available: true)
        guard case .stopped = run.state else { return XCTFail("Expected timeout") }
    }
    func testWorkflowGenerationChangeAndTransferInvalidatePausedRun() {
        var run = WorkflowExecution(workflow: TerminalWorkflow(name: "x", steps: [.init(.pause)]), generation: UUID())
        run.begin(at: 0); run.pause(); run.tick(at: 1, generation: UUID(), available: false)
        guard case .stopped = run.state else { return XCTFail("Expected cancellation") }
    }
    func testWorkflowRejectsInvalidAndMultilineSendSteps() {
        XCTAssertThrowsError(try TerminalWorkflow(name: "x", steps: [.init(.send, "one\ntwo")]).validate())
        XCTAssertThrowsError(try TerminalWorkflow(name: "x", steps: [.init(.waitRegex, "[")]).validate())
        XCTAssertThrowsError(try TerminalWorkflow(name: "x", steps: [.init(.waitText, "", timeout: .infinity)]).validate())
    }
    func testReconnectHasFiniteBackoffAndAuthenticationFailuresRequireUserAction() {
        XCTAssertEqual((0..<3).compactMap(SSHReconnectPolicy.delay), [2, 5, 10])
        XCTAssertNil(SSHReconnectPolicy.delay(after: 3)); XCTAssertNil(SSHReconnectPolicy.delay(after: -1))
        XCTAssertTrue(SSHReconnectPolicy.requiresUserAction("Permission denied (publickey)."))
        XCTAssertTrue(SSHReconnectPolicy.requiresUserAction("Host key verification failed."))
        XCTAssertTrue(SSHReconnectPolicy.requiresUserAction("Enter passphrase for key:"))
        XCTAssertFalse(SSHReconnectPolicy.requiresUserAction("Connection timed out"))
        XCTAssertFalse(SSHReconnectPolicy.requiresUserAction("Connection reset by peer"))
    }
    private func profile(_ name: String) -> ConnectionProfile { ConnectionProfile(name: name, kind: .direct, host: name + ".example", username: "user", authentication: .password) }
    func testJumpRoutesResolveWithoutMutatingProfilesAndRejectCyclesMissingAndDuplicates() throws {
        var first = profile("first"), second = profile("second"), target = profile("target"), catalog = Catalog()
        second.workbench = ConnectionWorkbenchSettings(); second.workbench?.jumpHosts = [first.id]
        target.workbench = ConnectionWorkbenchSettings(); target.workbench?.jumpHosts = [second.id]
        catalog.connections = [first, second, target]
        XCTAssertEqual(try ConnectionRoute.resolve(target, catalog: catalog).map(\.id), [first.id, second.id, target.id])
        first.workbench = ConnectionWorkbenchSettings(); first.workbench?.jumpHosts = [target.id]; catalog.connections[0] = first
        XCTAssertThrowsError(try ConnectionRoute.resolve(target, catalog: catalog))
        catalog.connections = [second, target]; XCTAssertThrowsError(try ConnectionRoute.resolve(target, catalog: catalog))
        catalog.connections = [profile("first"), second, target]
        target.workbench?.jumpHosts = [second.id, second.id]
        XCTAssertThrowsError(try ConnectionRoute.resolve(target, catalog: catalog))
    }
    func testSnapshotRoundTripContainsOnlyReferencesAndRejectsDuplicateTabsAndInvalidRatios() throws {
        let id = UUID(), pane = WorkspacePane(tabs: [id])
        let tab = WorkspaceTabSnapshot(id: id, profileID: UUID(), name: "prod", color: nil, locked: true)
        let window = WorkspaceWindowSnapshot(root: .pane(pane), activePane: pane.id, tabs: [tab], frame: [0, 0, 1280, 820], inspectorWidth: 280, filesHeight: 260, presentation: "terminal")
        let snapshot = WorkspaceSnapshot(name: "ops", windows: [window]); try snapshot.validate()
        let data = try JSONEncoder().encode(snapshot), restored = try JSONDecoder().decode(WorkspaceSnapshot.self, from: data)
        XCTAssertEqual(restored, snapshot)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("password"))
        XCTAssertThrowsError(try WorkspaceLayout(restoring: .split(id: UUID(), horizontal: true, ratio: .nan, first: .pane(pane), second: .pane(WorkspacePane())), activePane: pane.id))
        var bad = window; bad.tabs.append(tab); XCTAssertThrowsError(try bad.validate())
    }
    func testBatchChangesAndTemplatesPreserveEndpointAndExcludeSecretsAndForwards() throws {
        var original = profile("target"), change = ConnectionBatchChange()
        original.sshOptions = ConnectionOptions(); original.sshOptions?.forwards = [.init(kind: .local, listenPort: 2222)]
        let before = original
        change.favorite = false; change.keepAliveInterval = 45; try change.apply(to: &original)
        XCTAssertEqual(original.host, before.host); XCTAssertEqual(original.credentialAccount, before.credentialAccount)
        XCTAssertEqual(original.sshOptions?.keepAliveInterval, 45); XCTAssertFalse(original.favorite)
        let template = ConnectionTemplate(name: "ops", profile: original), seeded = template.profile()
        XCTAssertTrue(seeded.host.isEmpty); XCTAssertNotEqual(seeded.id, original.id); XCTAssertNil(seeded.sshOptions?.forwards)
        XCTAssertNil(seeded.workbench)
    }
    func testSensitiveSnippetCannotPersistPlaintextOrExecute() throws {
        var command = QuickCommand(name: "secret", text: "", mode: .send); command.secretReference = UUID()
        try command.validate()
        command.text = "value"; XCTAssertThrowsError(try command.validate())
        command.text = ""; command.mode = .execute; XCTAssertThrowsError(try command.validate())
    }
    func testImportedRouteRemapsEveryHopAndCannotBindToAnExistingLocalID() throws {
        let jump = profile("jump"); var target = profile("target"), catalog = Catalog()
        target.workbench = ConnectionWorkbenchSettings(); target.workbench?.jumpHosts = [jump.id]
        catalog.connections = [jump, target]
        let imported = try ConnectionArchive(catalog: catalog).appendingWithIDMapping(to: catalog)
        let newTargetID = try XCTUnwrap(imported.connectionIDs[target.id]), newJumpID = try XCTUnwrap(imported.connectionIDs[jump.id])
        let newTarget = try XCTUnwrap(imported.catalog.connections.first { $0.id == newTargetID })
        XCTAssertEqual(newTarget.workbench?.jumpHosts, [newJumpID]); XCTAssertNotEqual(newJumpID, jump.id)
        XCTAssertEqual(try ConnectionRoute.resolve(newTarget, catalog: imported.catalog).map(\.id), [newJumpID, newTargetID])
        let partial = ConnectionArchive(catalog: catalog, ids: [target.id])
        XCTAssertThrowsError(try partial.appending(to: catalog))
        XCTAssertEqual(catalog.connections.count, 2)
    }
    func testTranscriptPauseGenerationRotationAndPermissions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-transcript-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let generation = UUID(), id = UUID(), writer = SessionTranscript(directory: directory, identifier: id, fileLimit: 128, totalLimit: 4096)
        try await writer.start(generation: generation, timestamps: false)
        try await writer.write(.init(sessionID: id, generation: UUID(), text: "wrong-generation", completeLine: true))
        for _ in 0..<7 { try await writer.write(.init(sessionID: id, generation: generation, text: String(repeating: "x", count: 100), completeLine: true)) }
        await writer.pause(); try await writer.write(.init(sessionID: id, generation: generation, text: "sensitive", completeLine: true)); await writer.stop()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 5)
        let text = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        XCTAssertFalse(text.contains("wrong-generation")); XCTAssertFalse(text.contains("sensitive"))
        let attributes = try FileManager.default.attributesOfItem(atPath: files[0].path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
    func testTranscriptRejectsSymlinkAndStopsWhenTotalQuotaIsReached() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Docklark-transcript-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let generation = UUID(), id = UUID(), outside = root.appendingPathComponent("outside")
        try Data("unchanged".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(id.uuidString + ".log"), withDestinationURL: outside)
        let writer = SessionTranscript(directory: root, identifier: id)
        do { try await writer.start(generation: generation); XCTFail("Symlink accepted") } catch {}
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "unchanged")
        let limited = SessionTranscript(directory: root, identifier: UUID(), totalLimit: 128)
        try await limited.start(generation: generation, timestamps: false)
        do { try await limited.write(.init(sessionID: UUID(), generation: generation, text: String(repeating: "x", count: 200), completeLine: true)); XCTFail("Quota accepted") } catch {}
    }
}
