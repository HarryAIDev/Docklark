import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class SessionMonitoringServiceTests: XCTestCase {
    private final class Requests {
        var metrics: [ResourceMonitor.Completion] = []
        var disks: [ResourceMonitor.Completion] = []
        var metricCancellations = 0
        var diskCancellations = 0
    }
    private func fixture() throws -> TerminalFixture {
        let fixture = try TerminalFixture()
        addTeardownBlock { await fixture.cleanup() }
        return fixture
    }
    private func service() throws -> (SessionMonitoringService, ResourceMonitorPreferences, Requests) {
        let suite = "Docklark.BackgroundMonitor." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let preferences = ResourceMonitorPreferences(defaults: defaults), requests = Requests()
        let service = SessionMonitoringService(preferences: preferences, makeMonitor: {
            ResourceMonitor(schedulesAutomatically: false) { _, done in
                requests.metrics.append(done)
                return { requests.metricCancellations += 1 }
            }
        }, diskRunner: { _, done in
            requests.disks.append(done)
            return { requests.diskCancellations += 1 }
        })
        return (service, preferences, requests)
    }
    private func connect(_ f: TerminalFixture, forceCommand: Bool = true) async throws {
        try await f.local()
        let port = try f.startServer(forceCommand: forceCommand)
        try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port))
        try await f.wait { f.session.state == .connected }
    }
    private func sample(_ uptime: Int = 100, received: Int = 1000) -> Data {
        Data("""
        DOCKLARK_METRICS_V1
        host test-host
        cpu \(uptime) 0 0 900 0 0 0 0
        btime 1700000000
        MemTotal: 1000 kB
        MemAvailable: 400 kB
        SwapTotal: 0 kB
        SwapFree: 0 kB
        load 0.1 0.2 0.3
        uptime \(uptime)
        cores 1
        DOCKLARK_METRICS_END
        DOCKLARK_EXT_V1
        net\teth0\t\(received)\t1000\t
        route\teth0
        DOCKLARK_EXT_END
        """.utf8)
    }

    private func waitForSamples(_ requiredCount: Int, service: SessionMonitoringService,
                                fixture: TerminalFixture, interval: Int) async throws -> ResourceMonitorPresentation {
        let clock = ContinuousClock(), started = clock.now
        // A probe has its own 8 s process deadline. The 1 s preference is a
        // scheduling cadence, not its duration: Darwin's top takes two samples,
        // and refreshNow deliberately skips ticks while a request is in flight.
        // Bound each new sample by that deadline plus a tick and callback margin.
        let sampleBudget = Duration.seconds(8 + Double(interval) + 1)
        var deadline = clock.now + sampleBudget
        var lastCount = service.presentation(for: fixture.session).history.points.filter { $0.memory != nil }.count
        while true {
            let value = service.presentation(for: fixture.session)
            let count = value.history.points.filter { $0.memory != nil }.count
            if let error = value.collectionError {
                throw ConfigurationError("Background monitor failed after \(count)/\(requiredCount) samples: \(error)")
            }
            guard count >= lastCount else { throw ConfigurationError("Background monitor unexpectedly lost sample history") }
            if count > lastCount {
                print("Background monitor: samples=\(count), elapsed=\(started.duration(to: clock.now))")
                lastCount = count; deadline = clock.now + sampleBudget
            }
            if count >= requiredCount { return value }
            guard clock.now < deadline else {
                throw ConfigurationError("Background monitor made no progress: samples=\(count)/\(requiredCount), collecting=\(service.monitor(for: fixture.session).isCollecting), state=\(fixture.session.state)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    func testBackgroundAuthenticationHiddenWindowAndTransferKeepSameSampler() async throws {
        let f = try fixture(), (service, _, requests) = try service()
        service.register(f.session)
        XCTAssertTrue(requests.metrics.isEmpty)
        // There is no visible pane or inspector and authentication completes in the background.
        XCTAssertFalse(f.window.isVisible)
        try await connect(f)
        let monitor = service.monitor(for: f.session)
        monitor.refreshNow(); requests.metrics[0](.success(sample()))
        XCTAssertTrue(service.hasBackgroundActivity)
        XCTAssertEqual(requests.disks.count, 1)
        f.window.makeKeyAndOrderFront(nil); f.window.miniaturize(nil)
        service.refresh(); monitor.refreshNow(); requests.metrics[1](.success(sample(105, received: 2000)))
        f.window.deminiaturize(nil); f.window.orderOut(nil)
        service.register(f.session) // Rebinding/moving a session must not replace its sampler.
        XCTAssertTrue(monitor === service.monitor(for: f.session))
        let header = ZCodec.header(ZHeader(.rqinit)).map { String(format: "\\%03o", $0) }.joined()
        f.type("stty raw -echo; printf '\(header)'; sleep 10\r")
        try await f.wait { f.session.isTransferring }
        service.refresh(); monitor.refreshNow(); requests.metrics[2](.success(sample(110, received: 3000)))
        XCTAssertEqual(monitor.presentation.history.points.count, 3)
        XCTAssertEqual(monitor.presentation.networkRates["eth0"]?.received, 200)
        XCTAssertFalse(monitor.presentation.isStale)
        XCTAssertEqual(requests.metricCancellations, 0)
        XCTAssertEqual(requests.diskCancellations, 0)
        f.session.close()
        XCTAssertFalse(service.hasBackgroundActivity)
    }
    func testTabChangesAndCrossWindowMovesKeepCollectionAndHistory() async throws {
        let f = try fixture(), (service, _, requests) = try service()
        service.register(f.session); try await connect(f)
        let suite = "Docklark.MovingMonitor." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = WorkspaceViewPreferences(defaults: defaults)
        preferences.setVisible(.monitor, false)
        let store = CatalogStore(url: f.directory.appendingPathComponent("moving-catalog.json"))
        let source = SessionWindowController(store: store, allowsConnections: false, showsStartPage: false, viewPreferences: preferences)
        let destination = SessionWindowController(store: store, allowsConnections: false, showsStartPage: false, viewPreferences: preferences)
        defer {
            f.session.close(); source.window?.close(); destination.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        var layout = source.layout; layout.insert(f.session.id, in: layout.activePane)
        source.applyMovedLayout(layout, receiving: .ssh(f.session))
        let shared = SessionMonitoringService.shared.monitor(for: f.session)
        let monitor = service.monitor(for: f.session)
        monitor.refreshNow(); requests.metrics[0](.success(sample()))
        source.addHomeTab()
        XCTAssertNil(source.selected)
        monitor.refreshNow(); requests.metrics[1](.success(sample(105)))
        XCTAssertTrue(SessionMoveCoordinator.shared.move(f.session.id, from: source, to: destination, pane: destination.layout.activePane))
        XCTAssertTrue(SessionMonitoringService.shared.monitor(for: f.session) === shared)
        XCTAssertTrue(service.monitor(for: f.session) === monitor)
        destination.window?.orderOut(nil)
        monitor.refreshNow(); requests.metrics[2](.success(sample(110)))
        XCTAssertEqual(monitor.presentation.history.points.filter { $0.memory != nil }.count, 3)
        XCTAssertEqual(requests.metricCancellations, 0)
    }
    func testPauseSleepDisconnectAndReconnectCancelAndRejectLateReplies() async throws {
        let f = try fixture(), (service, preferences, requests) = try service()
        service.register(f.session)
        try await connect(f)
        let monitor = service.monitor(for: f.session)
        monitor.refreshNow(); requests.metrics[0](.success(sample()))
        let firstDisk = requests.disks[0]
        monitor.refreshNow()
        preferences.setEnabled(false)
        XCTAssertFalse(service.hasBackgroundActivity)
        XCTAssertEqual(requests.metricCancellations, 1); XCTAssertEqual(requests.diskCancellations, 1)
        requests.metrics[1](.success(sample(105)))
        firstDisk(.failure(.timeout))
        XCTAssertNil(service.presentation(for: f.session).filesystemError)
        XCTAssertEqual(monitor.presentation.sample?.uptime, 100)
        preferences.setEnabled(true)
        XCTAssertTrue(service.hasBackgroundActivity)
        monitor.refreshNow(); requests.metrics[2](.success(sample(110)))
        XCTAssertNil(monitor.presentation.cpuPercent)
        XCTAssertGreaterThan(monitor.presentation.history.points.count, 1)
        let diskAfterResume = requests.disks.last!
        monitor.refreshNow(); service.setSleeping(true)
        XCTAssertFalse(service.hasBackgroundActivity); XCTAssertFalse(monitor.isCollecting)
        diskAfterResume(.failure(.timeout))
        XCTAssertNil(service.presentation(for: f.session).filesystemError)
        service.setSleeping(false)
        XCTAssertTrue(monitor === service.monitor(for: f.session)); XCTAssertTrue(service.hasBackgroundActivity)
        monitor.refreshNow()
        let oldReply = requests.metrics.last!
        f.session.disconnect()
        XCTAssertFalse(monitor.isCollecting); XCTAssertFalse(service.hasBackgroundActivity)
        oldReply(.success(sample(120)))
        XCTAssertEqual(monitor.presentation.sample?.uptime, 110)
        try await f.wait { f.session.state == .local }
        f.session.reconnect(); try await f.wait { f.session.state == .connected }
        let newMonitor = service.monitor(for: f.session)
        XCTAssertFalse(newMonitor === monitor); XCTAssertNil(newMonitor.presentation.sample)
        oldReply(.success(sample(130)))
        XCTAssertNil(newMonitor.presentation.sample)
        newMonitor.refreshNow(); requests.metrics.last?(.success(sample(140)))
        XCTAssertEqual(newMonitor.presentation.sample?.uptime, 140)
        f.session.close(); XCTAssertFalse(newMonitor.isCollecting)
        XCTAssertFalse(service.hasBackgroundActivity)
    }
    func testRealLoopbackSSHCollectsWhileWindowIsHidden() async throws {
        let f = try fixture()
        let suite = "Docklark.RealBackgroundMonitor." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ResourceMonitorPreferences(defaults: defaults)
        preferences.setInterval(1)
        let service = SessionMonitoringService(preferences: preferences)
        service.register(f.session)
        try await connect(f, forceCommand: false)
        XCTAssertFalse(f.window.isVisible)
        let value = try await waitForSamples(3, service: service, fixture: f, interval: preferences.interval)
        XCTAssertEqual(value.sample?.platform, .macOS)
        XCTAssertNotNil(value.cpuPercent)
        XCTAssertFalse(value.isStale)
        XCTAssertFalse(value.networkHistory.isEmpty)
        XCTAssertTrue(service.hasBackgroundActivity)
        let count = value.history.points.filter { $0.memory != nil }.count
        let header = ZCodec.header(ZHeader(.rqinit)).map { String(format: "\\%03o", $0) }.joined()
        f.type("stty raw -echo; printf '\(header)'; sleep 10\r")
        try await f.wait { f.session.isTransferring }
        _ = try await waitForSamples(count + 1, service: service, fixture: f, interval: preferences.interval)
        XCTAssertTrue(f.session.isTransferring)
        XCTAssertFalse(service.presentation(for: f.session).isStale)
        f.session.close(); XCTAssertFalse(service.hasBackgroundActivity)
    }
    func testAssetChangeClearsAllSamplesAndRejectsLateRepliesWithoutChangingEntry() async throws {
        let f = try fixture(), (service, _, requests) = try service()
        service.register(f.session); try await connect(f, forceCommand: false)
        let entry = try f.session.prepareConnectionChannel()
        let transport = f.session.inputGeneration
        let old = service.monitor(for: f.session)
        old.refreshNow(); requests.metrics.last?(.success(sample()))
        let diskReply = try XCTUnwrap(requests.disks.last)
        old.refreshNow(); let metricReply = try XCTUnwrap(requests.metrics.last)
        f.type("printf '\\033]2;ssh://root@192.0.2.242\\007'\r")
        try await f.wait { f.session.resourceMonitorTarget?.interactiveAsset?.host == "192.0.2.242" }
        XCTAssertEqual(f.session.inputGeneration, transport)
        XCTAssertNotEqual(f.session.monitoringGeneration, transport)
        XCTAssertEqual(try f.session.prepareConnectionChannel(), entry, "SFTP must retain the original authenticated entry")
        let next = service.monitor(for: f.session)
        XCTAssertFalse(next === old); XCTAssertNil(next.presentation.sample)
        metricReply(.success(sample(200))); diskReply(.success(Data("bad disk data".utf8)))
        XCTAssertNil(service.presentation(for: f.session).sample)
        XCTAssertNil(service.presentation(for: f.session).filesystemUpdatedAt)
        let firstAsset = f.session.monitoringGeneration
        f.type("printf '\\n空闲时间超过30分钟，断开连接\\n[Host]>'; read -r ignored; printf 'MENU_%s\\n' ALIVE\r")
        try await f.wait { f.session.resourceMonitorTarget == nil }
        XCTAssertNotEqual(f.session.monitoringGeneration, firstAsset)
        XCTAssertNil(service.presentation(for: f.session).sample)
        XCTAssertTrue(f.session.canSendCommands)
        f.type("\r")
        try await f.wait { f.output.contains("MENU_ALIVE") }
        XCTAssertEqual(f.session.state, .connected)
    }
    func testPrimaryShellExitReleasesPersistentMonitorAndReturnsToLocal() async throws {
        try await checkPrimaryShellExit(autoLocal: true)
    }
    func testPrimaryShellExitReleasesPersistentMonitorWithAutoLocalDisabled() async throws {
        try await checkPrimaryShellExit(autoLocal: false)
    }
    private func checkPrimaryShellExit(autoLocal: Bool) async throws {
        let suite = "Docklark.PrimaryExit." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = TerminalBehaviorSettings(defaults: defaults)
        preferences[.autoLocal] = autoLocal
        let f = try TerminalFixture(preferences: preferences)
        addTeardownBlock { await f.cleanup() }
        // Both the user and the private monitor select an asset on the same
        // loopback master. Neither channel can skip the simulated bastion menu.
        let script = f.directory.appendingPathComponent("menu.sh")
        try """
        printf 'Opt> '
        read -r host && test "$host" = '127.0.0.1' || exit 1
        printf '\\033]2;ssh://%s@127.0.0.1\\007' "$(id -un)"
        exec /bin/zsh -f
        """.write(to: script, atomically: true, encoding: .utf8)
        try await f.local()
        let port = try f.startServer(shellScript: script)
        try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port))
        try await f.wait { f.session.state == .connected && f.output.contains("Opt>") }
        f.type("127.0.0.1\r")
        try await f.wait { f.session.resourceMonitorTarget?.interactiveAsset?.host == "127.0.0.1" }
        try await f.waitForInteractiveShell()
        let target = try XCTUnwrap(f.session.resourceMonitorTarget)
        let transport = f.session.inputGeneration
        XCTAssertNotEqual(transport, target.generation)
        defer { InteractiveAssetChannel.invalidate(target.generation) }
        // Keep a real multiplexed PTY idle after a successful query, just as
        // the bastion monitor does between samples. Only the primary shell exits.
        let reply: Data = try await withCheckedThrowingContinuation { continuation in
            RemoteToolExecutor.run(target: target, command: "printf MONITOR_READY", timeout: 5) { continuation.resume(with: $0) }
        }
        XCTAssertEqual(String(decoding: reply, as: UTF8.self), "MONITOR_READY")
        XCTAssertFalse(f.output.contains("MONITOR_READY"))
        f.type("printf '\\n空闲时间超过30分钟，断开连接\\n[Host]>\\n空闲时间超过30分钟，断开连接\\n'; exit 17\r")
        try await f.wait { f.session.state == (autoLocal ? .local : .disconnected) }
        XCTAssertTrue(f.output.contains(L10n.text("ssh_session.ssh_exited_exit_code", "17")))
        XCTAssertNotEqual(f.session.inputGeneration, transport)
        XCTAssertNil(f.session.resourceMonitorTarget)
        XCTAssertNil(f.session.sftpEndpoint)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.socketPath))
        XCTAssertEqual(f.session.canSendCommands, autoLocal)
        if !autoLocal {
            f.session.startLocalShell()
            try await f.wait { f.session.state == .local }
        }
        f.type("printf 'BACK_%s\\n' LOCAL\r")
        try await f.wait { f.output.contains("BACK_LOCAL") }
        f.session.reconnect()
        try await f.wait { f.session.state == .connected && f.session.resourceMonitorTarget == nil }
        f.type("127.0.0.1\r")
        try await f.wait { f.session.resourceMonitorTarget?.interactiveAsset?.host == "127.0.0.1" }
        XCTAssertNotEqual(f.session.monitoringGeneration, target.generation)
        try await f.waitForInteractiveShell()
    }
    func testDirectNestedChannelPinsIdentityAndCancellationNeverStopsSourceTerminal() async throws {
        let f = try fixture(); try await connect(f, forceCommand: false)
        var target = try f.session.prepareConnectionChannel().target
        let known = f.directory.appendingPathComponent("nested_known_hosts")
        let key = try String(contentsOf: f.directory.appendingPathComponent("host.pub"), encoding: .utf8).split(separator: " ").prefix(2).joined(separator: " ")
        try "[127.0.0.1]:\(target.port) \(key)\n".write(to: known, atomically: true, encoding: .utf8)
        let command = "ssh -F /dev/null -i " + ShellArgument.quote(f.directory.appendingPathComponent("identity").path)
            + " -o " + ShellArgument.quote("UserKnownHostsFile=" + known.path) + " -p " + String(target.port) + " " + NSUserName() + "@127.0.0.1"
        target.nestedHops = [try XCTUnwrap(NestedSSHHop(command: command))]
        defer { InteractiveAssetChannel.invalidate(target.generation) }
        let bytes: Data = try await withCheckedThrowingContinuation { continuation in
            _ = RemoteToolExecutor.run(target: target, command: "printf NESTED_ACTUAL_CHANNEL; uname -s", timeout: 12) { continuation.resume(with: $0) }
        }
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "NESTED_ACTUAL_CHANNELDarwin\n")
        var cancel: (() -> Void)?
        let error: ResourceMonitorError? = await withCheckedContinuation { continuation in
            cancel = RemoteToolExecutor.run(target: target, command: "sleep 4; printf MUST_NOT_RETURN", timeout: 8) { result in
                if case .failure(let error) = result { continuation.resume(returning: error) }
                else { continuation.resume(returning: nil) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { cancel?() }
        }
        XCTAssertEqual(error, .cancelled)
        XCTAssertEqual(f.session.state, .connected); XCTAssertTrue(f.session.canSendCommands)
        XCTAssertFalse(f.output.contains("tcgetattr"))
        XCTAssertFalse(f.output.contains("NESTED_ACTUAL_CHANNEL"))
        XCTAssertFalse(f.output.contains("DocklarkAI="))
        let operation = try RemoteToolCommand.container(String(repeating: "a", count: 64), action: "stop")
        let routed = target.routedCommand(operation)
        XCTAssertTrue(routed.contains("StrictHostKeyChecking=yes")); XCTAssertTrue(routed.contains("UserKnownHostsFile="))
        XCTAssertTrue(routed.contains("docker stop")); XCTAssertTrue(routed.contains(String(target.port)))
    }
    func testCancellingAuxiliaryBootstrapRestoresUsableLocalInput() async throws {
        let f = try fixture(); try await connect(f, forceCommand: false)
        var target = try f.session.prepareConnectionChannel().target
        target.interactiveAsset = try XCTUnwrap(SSHAssetEndpoint(title: "ssh://root@192.0.2.10"))
        let auxiliary = try f.session.makeDuplicate()
        defer { auxiliary.close() }
        auxiliary.configureAuxiliary(source: f.session, target: target, command: "printf MUST_NOT_RUN_ON_ENTRY")
        auxiliary.start(); try await f.wait { auxiliary.state == .connected }
        XCTAssertFalse(auxiliary.canAcceptInput)
        auxiliary.disconnect(); try await f.wait { auxiliary.state == .local }
        XCTAssertTrue(auxiliary.canAcceptInput); XCTAssertTrue(auxiliary.canSendCommands)
        XCTAssertFalse(String(decoding: auxiliary.terminal.getBufferAsData(), as: UTF8.self).contains("MUST_NOT_RUN_ON_ENTRY"))
        XCTAssertEqual(f.session.state, .connected)
    }
    func testAuxiliaryTerminalRendersOutputFromItsOwnGeneration() async throws {
        let f = try fixture(); try await connect(f, forceCommand: false)
        let target = try f.session.prepareConnectionChannel().target
        let auxiliary = try f.session.makeDuplicate()
        addTeardownBlock { @MainActor in
            auxiliary.close()
            for _ in 0..<150 where auxiliary.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        }
        auxiliary.configureAuxiliary(source: f.session, target: target, command: "printf AUXILIARY_VISIBLE_RECEIPT; sleep 0.5")
        auxiliary.start()
        try await f.wait { String(decoding: auxiliary.terminal.getBufferAsData(), as: UTF8.self).contains("AUXILIARY_VISIBLE_RECEIPT") }
        XCTAssertEqual(f.session.state, .connected)
        XCTAssertFalse(f.output.contains("AUXILIARY_VISIBLE_RECEIPT"))
        XCTAssertNotEqual(auxiliary.inputGeneration, f.session.inputGeneration)
    }
}
