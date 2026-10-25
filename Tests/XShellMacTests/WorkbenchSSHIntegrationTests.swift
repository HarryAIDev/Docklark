import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
private final class RouteTestVault: PasswordVault {
    func password(account: String) async throws -> String? { XCTFail("Key authentication must not read stored passwords"); return nil }
    func save(_ password: String, account: String) async throws { XCTFail("Unexpected write") }
    func remove(account: String) async throws { XCTFail("Unexpected removal") }
}

@MainActor
final class WorkbenchSSHIntegrationTests: XCTestCase {
    private func wait(_ predicate: () -> Bool, seconds: Double = 8) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate())
    }
    private func profile(_ fixture: TerminalFixture, port: Int, name: String) -> ConnectionProfile {
        ConnectionProfile(name: name, kind: .direct, host: "127.0.0.1", port: port, username: NSUserName(), identityFile: fixture.directory.appendingPathComponent("identity").path, authentication: .privateKey)
    }
    private func knownHosts(_ entries: [(TerminalFixture, Int)], at url: URL) throws {
        let text = try entries.map { fixture, port in
            let key = try String(contentsOf: fixture.directory.appendingPathComponent("host.pub"), encoding: .utf8).split(separator: " ").prefix(2).joined(separator: " ")
            return "[127.0.0.1]:\(port) " + key
        }.joined(separator: "\n") + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    private func connectedRuntime(_ fixture: TerminalFixture) async throws -> WorkbenchSessionController {
        let port = try fixture.startServer(), known = fixture.directory.appendingPathComponent("workflow_known_hosts")
        try knownHosts([(fixture, port)], at: known)
        let store = CatalogStore(url: fixture.directory.appendingPathComponent("workflow-data/catalog.json"), passwords: RouteTestVault())
        let runtime = WorkbenchSessionController(session: fixture.session, store: WorkbenchStore.forCatalog(store))
        fixture.session.workbench = runtime
        fixture.session.startLocalShell(); try await wait { fixture.session.state == .local }
        let arguments = ["ssh", "-F", "/dev/null", "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=" + known.path,
            "-o", "IdentitiesOnly=yes", "-i", fixture.directory.appendingPathComponent("identity").path, "-p", String(port), "\(NSUserName())@127.0.0.1"]
        XCTAssertTrue(fixture.session.sendCommand(arguments.map(SessionBridge.shellQuote).joined(separator: " "), execute: true))
        try await wait { fixture.session.state == .connected }
        return runtime
    }
    func testStepConfirmationDelayDoesNotConsumeNextWaitTimeout() async throws {
        let fixture = try TerminalFixture()
        defer { Task { await fixture.cleanup() } }
        let runtime = try await connectedRuntime(fixture)
        var approvalFinished = 0.0, confirmations = 0
        runtime.approveWorkflowStep = { _, _ in
            confirmations += 1
            Thread.sleep(forTimeInterval: 2.2)
            approvalFinished = ProcessInfo.processInfo.systemUptime
            return true
        }
        var step = WorkflowStep(.execute, ": # confirmed step")
        step.requiresConfirmation = true
        runtime.run(TerminalWorkflow(name: "confirmation delay", steps: [step, .init(.waitText, "CONFIRM_MATCH", timeout: 2)]))
        XCTAssertEqual(confirmations, 1); XCTAssertEqual(runtime.execution?.state, .waiting)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(runtime.execution).startedAt, approvalFinished)
        XCTAssertTrue(fixture.session.sendCommand("printf '%s%s\\n' 'CONFIRM_' 'MATCH'", execute: true))
        try await wait { runtime.execution?.state == .completed }
    }
    func testSensitiveInputDelayStartsNextWaitAfterInputAndKeepsLoggingPaused() async throws {
        let fixture = try TerminalFixture()
        defer { Task { await fixture.cleanup() } }
        let runtime = try await connectedRuntime(fixture)
        runtime.startLogging()
        var inputFinished = 0.0
        runtime.requestWorkflowInput = { _, _ in
            Thread.sleep(forTimeInterval: 2.2)
            inputFinished = ProcessInfo.processInfo.systemUptime
            return (": # non-sensitive input fixture", true)
        }
        runtime.run(TerminalWorkflow(name: "input delay", steps: [.init(.input, "Fixture input"), .init(.waitText, "INPUT_MATCH", timeout: 2)]))
        XCTAssertEqual(runtime.execution?.state, .waiting)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(runtime.execution).startedAt, inputFinished)
        XCTAssertTrue(runtime.logPaused)
        XCTAssertTrue(fixture.session.sendCommand("printf '%s%s\\n' 'INPUT_' 'MATCH'", execute: true))
        try await wait { runtime.execution?.state == .completed }
        runtime.stopLogging(); await runtime.flushTranscript()
    }
    func testCancelledOrStoppedPromptsCannotSendOrResumeWorkflow() async throws {
        let fixture = try TerminalFixture()
        defer { Task { await fixture.cleanup() } }
        let runtime = try await connectedRuntime(fixture)
        var step = WorkflowStep(.execute, "echo SHOULD_NEVER_BE_SENT")
        step.requiresConfirmation = true
        runtime.approveWorkflowStep = { _, _ in false }
        runtime.run(TerminalWorkflow(name: "cancel confirmation", steps: [step]))
        if case .stopped = runtime.execution?.state {} else { XCTFail("Cancelled confirmation must stop the workflow") }
        runtime.approveWorkflowStep = { [weak runtime] _, _ in runtime?.stopWorkflow(); return true }
        runtime.run(TerminalWorkflow(name: "late confirmation", steps: [step]))
        if case .stopped = runtime.execution?.state {} else { XCTFail("Stopped workflow must reject a late confirmation") }
        runtime.requestWorkflowInput = { _, _ in nil }
        runtime.run(TerminalWorkflow(name: "cancel input", steps: [.init(.input), step]))
        if case .stopped = runtime.execution?.state {} else { XCTFail("Cancelled input must stop the workflow") }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(fixture.output.contains("SHOULD_NEVER_BE_SENT"))
    }
    func testSingleAndTwoJumpMastersReachFinalHostWithStrictPinnedHostKeys() async throws {
        let first = try TerminalFixture(), second = try TerminalFixture(), destination = try TerminalFixture()
        defer { Task { await first.cleanup(); await second.cleanup(); await destination.cleanup() } }
        let firstPort = try first.startServer(forceCommand: false, sftp: true), secondPort = try second.startServer(forceCommand: false, sftp: true), port = try destination.startServer(forceCommand: false, sftp: true)
        let known = first.directory.appendingPathComponent("route_known_hosts")
        try knownHosts([(first, firstPort), (second, secondPort), (destination, port)], at: known)
        let a = profile(first, port: firstPort, name: "first"), b = profile(second, port: secondPort, name: "second"), target = profile(destination, port: port, name: "destination")
        for profiles in [[a, target], [a, b, target]] {
            let route = SSHJumpRouteController(knownHostsFile: known)
            defer { route.close() }
            try await route.prepare(profiles, passwords: RouteTestVault(), preparePasswordAccess: nil)
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            var args = try target.configuration().arguments; args.removeAll { $0 == "-tt" }
            process.arguments = ["-T", "-o", "UserKnownHostsFile=" + known.path, "-o", "BatchMode=yes"] + route.destinationArguments(target) + args + ["printf 'ROUTE_READY\\n'"]
            process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
            try process.run(); try await wait { !process.isRunning }
            if process.isRunning { process.terminate() }
            XCTAssertEqual(process.terminationStatus, 0)
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(text, "ROUTE_READY\n")
            route.close()
        }
    }
    func testAuthenticatedTextDrivesWorkflowAndTranscriptWithoutRecordingAuthentication() async throws {
        let fixture = try TerminalFixture()
        defer { Task { await fixture.cleanup() } }
        let port = try fixture.startServer(), known = fixture.directory.appendingPathComponent("workbench_known_hosts")
        try knownHosts([(fixture, port)], at: known)
        let store = CatalogStore(url: fixture.directory.appendingPathComponent("workbench-data/catalog.json"), passwords: RouteTestVault())
        let settings = WorkbenchStore.forCatalog(store)
        let runtime = WorkbenchSessionController(session: fixture.session, store: settings); fixture.session.workbench = runtime
        fixture.session.startLocalShell(); try await wait { fixture.session.state == .local }
        let arguments = ["ssh", "-F", "/dev/null", "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=" + known.path,
            "-o", "IdentitiesOnly=yes", "-i", fixture.directory.appendingPathComponent("identity").path, "-p", String(port), "\(NSUserName())@127.0.0.1"]
        XCTAssertTrue(fixture.session.sendCommand(arguments.map(SessionBridge.shellQuote).joined(separator: " "), execute: true))
        try await wait { fixture.session.state == .connected }
        runtime.startLogging()
        XCTAssertTrue(fixture.session.sendCommand("printf 'WORKBENCH_LOG_TEST\\n'", execute: true))
        let workflow = TerminalWorkflow(name: "integration", steps: [.init(.execute, "printf 'WORKFLOW_PASS\\n'"), .init(.waitRegex, "(?m)^WORKFLOW_PASS$", timeout: 3), .init(.pause), .init(.execute, "echo MUST_NOT_RUN")])
        runtime.run(workflow)
        try await wait { runtime.execution?.state == .paused }
        XCTAssertEqual(runtime.execution?.index, 3)
        runtime.stopWorkflow(); runtime.pauseLogging(); await runtime.flushTranscript()
        XCTAssertTrue(fixture.session.sendCommand("printf 'AFTER_PAUSE_MARKER\\n'", execute: true))
        try await Task.sleep(for: .milliseconds(150)); runtime.stopLogging(); await runtime.flushTranscript()
        let files = try FileManager.default.contentsOfDirectory(at: settings.transcriptDirectory, includingPropertiesForKeys: nil)
        let text = try files.filter { $0.pathExtension == "log" }.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        XCTAssertTrue(text.contains("WORKBENCH_LOG_TEST")); XCTAssertTrue(text.contains("WORKFLOW_PASS"))
        XCTAssertFalse(text.contains("AFTER_PAUSE_MARKER")); XCTAssertFalse(text.contains("MUST_NOT_RUN"))
        XCTAssertFalse(text.contains("StrictHostKeyChecking")); XCTAssertFalse(text.contains("DOCKLARK_ASKPASS"))
    }
    func testConnectedSettingsRequireRuleAndWorkflowSelections() async throws {
        let fixture = try TerminalFixture()
        defer { Task { await fixture.cleanup() } }
        let port = try fixture.startServer(), known = fixture.directory.appendingPathComponent("settings_known_hosts")
        try knownHosts([(fixture, port)], at: known)
        let store = CatalogStore(url: fixture.directory.appendingPathComponent("settings-data/catalog.json"), passwords: RouteTestVault())
        XCTAssertTrue(store.upsert(fixture.session.profile))
        let configuration = WorkbenchStore.forCatalog(store)
        fixture.session.workbench = WorkbenchSessionController(session: fixture.session, store: configuration)
        fixture.session.startLocalShell(); try await wait { fixture.session.state == .local }
        let arguments = ["ssh", "-F", "/dev/null", "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=" + known.path,
            "-o", "IdentitiesOnly=yes", "-i", fixture.directory.appendingPathComponent("identity").path, "-p", String(port), "\(NSUserName())@127.0.0.1"]
        XCTAssertTrue(fixture.session.sendCommand(arguments.map(SessionBridge.shellQuote).joined(separator: " "), execute: true))
        try await wait { fixture.session.state == .connected }
        let settings = WorkbenchSettingsController(catalog: store, sessionProvider: { [weak session = fixture.session] in session })
        settings.showWindow(nil); defer { settings.close() }
        let root = try XCTUnwrap(settings.window?.contentView)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func button(_ title: String) throws -> NSButton { try XCTUnwrap(descendants(root).compactMap { $0 as? NSButton }.first { $0.title == title }) }
        XCTAssertFalse(try button(toolText("用于此会话", "Use for session")).isEnabled)
        XCTAssertFalse(try button(toolText("用于连接", "Use for connection")).isEnabled)
        XCTAssertFalse(try button(toolText("清除全局", "Clear global")).isEnabled)
        XCTAssertTrue(configuration.modify { $0.highlightSets = [TerminalRuleSet(name: "one", rules: [TerminalTextRule(name: "error", pattern: "ERROR")])] })
        XCTAssertTrue(try button(toolText("用于此会话", "Use for session")).isEnabled)
        XCTAssertTrue(try button(toolText("用于连接", "Use for connection")).isEnabled)
        let pages = try XCTUnwrap(descendants(root).compactMap { $0 as? NSSegmentedControl }.first)
        pages.selectedSegment = 2
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pages.action), to: pages.target, from: pages))
        XCTAssertFalse(try button(toolText("运行", "Run")).isEnabled)
        XCTAssertFalse(try button(toolText("单步", "Step")).isEnabled)
        XCTAssertTrue(configuration.modify { $0.workflows = [TerminalWorkflow(name: "pause", steps: [.init(.pause)])] })
        XCTAssertTrue(try button(toolText("运行", "Run")).isEnabled)
        XCTAssertTrue(try button(toolText("单步", "Step")).isEnabled)
        XCTAssertFalse(try button(toolText("停止", "Stop")).isEnabled)
    }
}
