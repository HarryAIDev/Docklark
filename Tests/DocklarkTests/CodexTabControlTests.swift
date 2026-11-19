import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class CodexTabControlTests: XCTestCase {
    private func fixture() throws -> TerminalFixture {
        let f = try TerminalFixture()
        addTeardownBlock { await f.cleanup() }
        return f
    }
    private func workspace(_ fixtures: [TerminalFixture]) throws -> SessionWindowController {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-control-test-\(UUID())")
        let w = SessionWindowController(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")),
            allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        for f in fixtures {
            var layout = w.layout; layout.insert(f.session.id, in: layout.activePane)
            w.applyMovedLayout(layout, receiving: .ssh(f.session))
        }
        w.showWindow(nil); w.window?.setContentSize(NSSize(width: 1340, height: 760))
        w.window?.contentView?.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in w.window?.close(); try? FileManager.default.removeItem(at: directory) }
        return w
    }
    private func claim(_ router: CodexControlRouter, _ s: SSHSession) async throws -> UUID {
        let response = await router.handle(.init(action: .claim, tab: s.id, generation: s.inputGeneration, task: "检查进程"))
        return try XCTUnwrap(response.lease, response.error ?? "")
    }
    private func write(_ router: CodexControlRouter, _ lease: UUID, _ id: Int, text: String? = nil,
                       enter: Bool = false, key: String? = nil) async throws {
        let result = await router.handle(.init(action: key == nil ? .send : .key, lease: lease, requestID: id,
                                              text: text, enter: enter, key: key))
        XCTAssertEqual(result.accepted, id, result.error ?? "")
        if !result.ok { throw WireError(result.error ?? "write failed") }
    }
    private func tabButton(_ session: SSHSession, in w: SessionWindowController) throws -> SessionTabButton {
        try XCTUnwrap(w.panes.values.flatMap(\.tabButtons).first { $0.sessionID == session.id })
    }

    func testBackgroundWritesKeepDraftAndFocusAcrossTabsSplitsAndWindows() async throws {
        let a = try fixture(), b = try fixture(), w = try workspace([a, b]), other = try workspace([])
        let router = CodexControlRouter(windows: { [w, other] })
        try await a.local(); try await b.local()
        a.session.displayName = "测试机"; b.session.displayName = "测试机"
        let inventory = await router.handle(.init(action: .tabs))
        XCTAssertEqual(inventory.tabs?.filter { $0.name == "测试机" }.count, 2)
        b.session.displayName = "发布机"
        w.select(b.session.id); b.type("printf USER_ONLY")
        let lease = try await claim(router, a.session)
        let busy = await router.handle(.init(action: .claim, tab: a.session.id, generation: a.session.inputGeneration, task: "other"))
        XCTAssertEqual(busy.error, "tab_already_controlled")
        XCTAssertEqual(try tabButton(a.session, in: w).codexTask, "检查进程")
        XCTAssertTrue(try tabButton(a.session, in: w).toolTip?.contains("检查进程") == true)
        XCTAssertNil(try tabButton(b.session, in: w).codexTask)
        try await write(router, lease, 1, text: "cd " + SessionBridge.shellQuote(a.directory.path), enter: true)
        try await write(router, lease, 2, text: "pwd -P > first; printf x >> count", enter: true)
        try await write(router, lease, 2, text: "pwd -P > first; printf x >> count", enter: true)
        try await a.wait { FileManager.default.fileExists(atPath: a.directory.appendingPathComponent("count").path) }
        XCTAssertEqual(try String(contentsOf: a.directory.appendingPathComponent("count"), encoding: .utf8), "x")
        let path = try String(contentsOf: a.directory.appendingPathComponent("first"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(URL(fileURLWithPath: path).resolvingSymlinksInPath().path, a.directory.resolvingSymlinksInPath().path)
        XCTAssertEqual(w.selected?.id, b.session.id); XCTAssertTrue(w.window?.firstResponder === b.session.terminal)
        if let evidence = UITestEvidence.directory {
            let url = URL(fileURLWithPath: evidence, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let pane = try XCTUnwrap(w.panes[w.layout.activePane])
            let view = pane.tabBar
            view.layoutSubtreeIfNeeded()
            let width = (pane.tabButtons.map { view.convert($0.bounds, from: $0).maxX }.max() ?? 0) + 42
            let region = NSRect(x: 0, y: 0, width: min(view.bounds.width, width), height: view.bounds.height)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: region))
            view.cacheDisplay(in: region, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: url.appendingPathComponent("codex-tab-control.png"))
        }
        var split = w.layout
        XCTAssertTrue(split.move(a.session.id, to: split.activePane, edge: .right))
        w.applyMovedLayout(split); w.select(b.session.id)
        try await write(router, lease, 3, text: "printf split > split", enter: true)
        try await a.wait { FileManager.default.fileExists(atPath: a.directory.appendingPathComponent("split").path) }
        XCTAssertTrue(w.window?.firstResponder === b.session.terminal)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(a.session.id, from: w, to: other, pane: other.layout.activePane))
        a.session.displayName = "renamed"
        w.window?.makeKeyAndOrderFront(nil); w.select(b.session.id)
        try await write(router, lease, 4, text: "printf moved > moved", enter: true)
        try await a.wait { FileManager.default.fileExists(atPath: a.directory.appendingPathComponent("moved").path) }
        XCTAssertEqual(try tabButton(a.session, in: other).codexTask, "检查进程")
        XCTAssertTrue(w.window?.firstResponder === b.session.terminal)
        b.type(" > " + SessionBridge.shellQuote(b.directory.appendingPathComponent("human").path) + "\r")
        try await b.wait { FileManager.default.fileExists(atPath: b.directory.appendingPathComponent("human").path) }
        XCTAssertEqual(try String(contentsOf: b.directory.appendingPathComponent("human"), encoding: .utf8), "USER_ONLY")
        let menu = try tabButton(a.session, in: other).makeContextMenu()
        let stopItem = try XCTUnwrap(menu.items.firstIndex { $0.title.contains("Codex") })
        menu.performActionForItem(at: stopItem)
        XCTAssertNil(a.session.codexLease)
        XCTAssertNil(try tabButton(a.session, in: other).codexTask)
        let stale = await router.handle(.init(action: .key, lease: lease, requestID: 5, key: "Enter"))
        XCTAssertEqual(stale.error, "lease_ended")
    }

    func testLoopbackSSHInteractiveVimTopAndGenerationInvalidation() async throws {
        let f = try fixture(), w = try workspace([f])
        let router = CodexControlRouter(windows: { [w] })
        try await f.local()
        let localGeneration = f.session.inputGeneration
        let old = try await claim(router, f.session)
        let port = try f.startServer()
        try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        try await f.waitForInteractiveShell()
        let stale = await router.handle(.init(action: .screen, lease: old))
        XCTAssertEqual(stale.error, "lease_ended")
        let staleClaim = await router.handle(.init(action: .claim, tab: f.session.id, generation: localGeneration, task: "stale"))
        XCTAssertEqual(staleClaim.error, "tab_or_generation_changed")
        let lease = try await claim(router, f.session)
        let file = f.directory.appendingPathComponent("interactive.txt")
        try "original\n".write(to: file, atomically: true, encoding: .utf8)
        try await write(router, lease, 1, text: "/usr/bin/vim -Nu NONE -n -i NONE " + SessionBridge.shellQuote(file.path), enter: true)
        try await f.wait { f.session.terminal.liveControlScreen().alternate && f.session.terminal.liveControlScreen().lines.contains("original") }
        try await write(router, lease, 2, text: "A 中文")
        try await write(router, lease, 3, key: "Escape")
        try await write(router, lease, 4, text: ":wq", enter: true)
        try await f.wait { !f.session.terminal.liveControlScreen().alternate }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original 中文\n")
        try await write(router, lease, 5, text: "TERM=xterm-256color /usr/bin/top -o cpu -s 1", enter: true)
        try await f.wait { f.session.terminal.liveControlScreen().lines.contains { $0.contains("Processes:") } }
        let before = await router.handle(.init(action: .screen, lease: lease))
        f.type("q")
        let manual = await router.handle(.init(action: .wait, lease: lease, since: before.revision, timeoutMs: 2000))
        XCTAssertGreaterThan(try XCTUnwrap(manual.sharedInputCount), try XCTUnwrap(before.sharedInputCount))
        try await write(router, lease, 6, text: "printf 'TOP_'\"EXITED\\n\"", enter: true)
        try await f.wait { f.output.contains("TOP_EXITED") }
        f.session.disconnect()
        let end = await router.handle(.init(action: .send, lease: lease, requestID: 7, text: "x"))
        XCTAssertEqual(end.error, "lease_ended")
    }

    func testLiveScreenIgnoresScrollbackAndPreservesCursorAndHighlights() async throws {
        let f = try fixture(), w = try workspace([f]), router = CodexControlRouter(windows: { [w] })
        try await f.local()
        let lease = try await claim(router, f.session)
        try await write(router, lease, 1, text: "for i in {1..90}; do echo line-$i; done; printf '\\033[7mchosen row\\033[0m\\n'", enter: true)
        try await f.wait { f.session.terminal.liveControlScreen().lines.contains("chosen row") }
        f.session.terminal.scrollTo(row: 0)
        let oldViewport = f.session.terminal.terminalStateSnapshot().viewportRow
        let result = await router.handle(.init(action: .wait, lease: lease, since: 0, timeoutMs: 0))
        let screen = try XCTUnwrap(result.screen), row = try XCTUnwrap(screen.lines.firstIndex(of: "chosen row"))
        XCTAssertTrue(screen.styles.contains { $0.row == row + screen.firstRow && $0.column == 0 && $0.sgr.contains(";7") })
        XCTAssertTrue(result.output?.contains("line-75") == true)
        XCTAssertEqual(f.session.terminal.terminalStateSnapshot().viewportRow, oldViewport)
        XCTAssertFalse(f.session.terminal.terminalStateSnapshot().visibleRows.contains { $0.text == "chosen row" })
        XCTAssertTrue((0..<screen.rows).contains(screen.cursorRow))
        let incompatible = await router.handle(.init(action: .key, lease: lease, requestID: 1, key: "Enter"))
        XCTAssertEqual(incompatible.error, "request_id_conflict")
    }

    func testRevocationDropsOnlyPendingControlWritesAndIdleWaitKeepsLease() async throws {
        let f = try fixture(), w = try workspace([f])
        var timestamp = ContinuousClock.now
        let router = CodexControlRouter(windows: { [w] }, now: { timestamp })
        try await f.local()
        let token = try await claim(router, f.session), owner = try XCTUnwrap(f.session.codexLease)
        let wait = Task { await router.handle(.init(action: .wait, lease: token, since: owner.revision, timeoutMs: 3000)) }
        try await f.wait { owner.waiters == 1 }
        timestamp += .seconds(700); router.expireIdle(); XCTAssertNotNil(f.session.codexLease)
        let deniedFile = f.directory.appendingPathComponent("revoked"), humanFile = f.directory.appendingPathComponent("human")
        f.type(":\r")
        XCTAssertTrue(f.session.writeCodexInput(Array(("touch " + SessionBridge.shellQuote(deniedFile.path) + "\r").utf8), lease: owner))
        f.type("touch " + SessionBridge.shellQuote(humanFile.path) + "\r")
        f.session.endCodexControl()
        let reply = await wait.value; XCTAssertEqual(reply.error, "lease_ended")
        try await f.wait { FileManager.default.fileExists(atPath: humanFile.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: deniedFile.path))
        _ = try await claim(router, f.session); timestamp += .seconds(600); router.expireIdle()
        XCTAssertNil(f.session.codexLease); XCTAssertEqual(f.session.state, .local)
    }

    func testCLIInstallationFramingAndDisabledSocket() async throws {
        let f = try fixture(), w = try workspace([f]), router = CodexControlRouter(windows: { [w] })
        try await f.local()
        let root = URL(fileURLWithPath: "/tmp/dlctl-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let packaged = try CodexControlInstallation.current()
        let install = CodexControlInstallation(launcher: root.appendingPathComponent("bin/docklark-cli"),
            skill: root.appendingPathComponent("skills/docklark"), executable: packaged.executable, packagedSkill: packaged.packagedSkill)
        try FileManager.default.createDirectory(at: install.skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "custom".write(to: install.skill, atomically: false, encoding: .utf8)
        XCTAssertThrowsError(try install.install(previous: [:]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: install.launcher.path))
        try FileManager.default.removeItem(at: install.skill)
        let links = try install.install(previous: [:]); XCTAssertEqual(try install.install(previous: links), links)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: install.skill.appendingPathComponent("SKILL.md").path))
        let moved = root.appendingPathComponent("relocated-client")
        try FileManager.default.createSymbolicLink(at: moved, withDestinationURL: packaged.executable)
        let relocated = CodexControlInstallation(launcher: install.launcher, skill: install.skill, executable: moved, packagedSkill: packaged.packagedSkill)
        _ = try relocated.install(previous: links)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: install.launcher.path), moved.path)
        let dir = root.appendingPathComponent("socket").path
        let socket = CodexControlSocket(directory: dir, router: router)
        try socket.start(); defer { socket.stop() }
        func exchange(_ req: CodexControlRequest) async throws -> CodexControlReply {
            try await Task.detached { try CodexControlWire.exchange(req, directory: dir) }.value
        }
        let tabs = try await exchange(CodexControlCLI.parse(["tabs"]))
        let tab = try XCTUnwrap(tabs.tabs?.first)
        let claim = try await exchange(CodexControlCLI.parse(["claim", "--tab", tab.id.uuidString, "--generation", tab.generation.uuidString, "--task", "socket"]))
        let token = try XCTUnwrap(claim.lease).uuidString
        var send = try CodexControlCLI.parse(["send", "--lease", token, "--request-id", "1", "--enter"])
        send.text = "printf 'SOCKET_'\"READY\\n\""
        let accepted = try await exchange(send); XCTAssertEqual(accepted.accepted, 1)
        try await f.wait { f.output.contains("SOCKET_READY") }
        let screen = try await exchange(CodexControlCLI.parse(["screen", "--lease", token]))
        XCTAssertTrue(screen.screen?.lines.contains("SOCKET_READY") == true)
        let wait = try await exchange(CodexControlCLI.parse(["wait", "--lease", token, "--since", String(screen.revision!), "--timeout-ms", "0"]))
        XCTAssertTrue(wait.ok)
        let released = try await exchange(CodexControlCLI.parse(["release", "--lease", token]))
        XCTAssertTrue(released.ok)
        socket.stop()
        XCTAssertThrowsError(try CodexControlWire.exchange(.init(action: .tabs), directory: dir))
        XCTAssertThrowsError(try CodexControlCLI.parse(["tabs", "--tab", tab.id.uuidString]))
    }

    func testOutputHistoryBoundsKeysAndObservedCommandCompletion() async throws {
        let f = try fixture(), w = try workspace([f]), router = CodexControlRouter(windows: { [w] })
        try await f.local()
        let token = try await claim(router, f.session), lease = try XCTUnwrap(f.session.codexLease)
        let row = Array((String(repeating: "x", count: 1024) + "\n").utf8)
        for _ in 0..<70 { lease.record(row) }
        let truncated = lease.observe(f.session, since: 0)
        XCTAssertEqual(truncated.truncated, true); XCTAssertLessThanOrEqual(truncated.output?.utf8.count ?? Int.max, 65536)
        let newest = lease.observe(f.session, since: lease.revision - 1)
        XCTAssertEqual(newest.truncated, false); XCTAssertEqual(newest.output, String(decoding: row, as: UTF8.self))
        let idle = await router.handle(.init(action: .wait, lease: token, since: lease.revision, timeoutMs: 0))
        XCTAssertEqual(idle.timedOut, true); XCTAssertNil(idle.shellCompletion)
        f.session.terminal.feed(text: "\u{1b}[?1h\u{1b}[38;5;16;48;2;1;2;3mMENU\u{1b}[m")
        XCTAssertEqual(f.session.terminal.controlKeyBytes("Down"), [27, 79, 66])
        XCTAssertEqual(f.session.terminal.controlKeyBytes("Ctrl-C"), [3])
        XCTAssertEqual(f.session.terminal.controlKeyBytes("Tab"), [9])
        XCTAssertTrue(f.session.terminal.liveControlScreen().styles.contains { $0.sgr.contains("38;5;16;48;2;1;2;3") })
        f.session.terminal.feed(text: "\u{1b}[?1l")
        XCTAssertEqual(f.session.terminal.controlKeyBytes("Down"), [27, 91, 66])
        try await write(router, token, 1, text: "false", enter: true)
        try await f.wait { lease.observe(f.session).shellCompletion?.exitCode == 1 }
        let started = f.directory.appendingPathComponent("sleep-started")
        let prior = lease.observe(f.session).shellCompletion?.revision
        try await write(router, token, 2, text: "touch " + SessionBridge.shellQuote(started.path) + "; sleep 20", enter: true)
        try await f.wait { FileManager.default.fileExists(atPath: started.path) }
        try await write(router, token, 3, key: "Ctrl-C")
        try await f.wait { lease.observe(f.session).shellCompletion?.revision != prior }
        try await write(router, token, 4, text: "echo 'AFTER_'INTERRUPT", enter: true)
        try await f.wait { f.output.contains("AFTER_INTERRUPT") }
    }

    func testReleaseDiscardsUnwrittenTailEvenWhenThePTYIsFull() async throws {
        let f = try fixture(), w = try workspace([f]), router = CodexControlRouter(windows: { [w] })
        try await f.local()
        let script = f.directory.appendingPathComponent("reader.py")
        let result = f.directory.appendingPathComponent("received"), ready = f.directory.appendingPathComponent("ready")
        try """
        import os, pathlib, sys, time, tty
        tty.setraw(0)
        os.write(1, b'READER_READY')
        until = time.monotonic() + 8
        while not pathlib.Path(sys.argv[1]).exists() and time.monotonic() < until:
            time.sleep(.01)
        data = b''
        while b'HUMAN_END' not in data:
            data += os.read(0, 65536)
        pathlib.Path(sys.argv[2]).write_bytes(data)
        """.write(to: script, atomically: true, encoding: .utf8)
        f.type("/usr/bin/python3 " + [script, ready, result].map { SessionBridge.shellQuote($0.path) }.joined(separator: " ") + "\r")
        try await f.wait { f.output.contains("READER_READY") }
        let token = try await claim(router, f.session), lease = try XCTUnwrap(f.session.codexLease)
        let text = String(repeating: "a", count: 32000)
        for id in 1...3 {
            let reply = lease.write(.init(action: .send, lease: token, requestID: id, text: text), to: f.session)
            XCTAssertTrue(reply.ok)
        }
        XCTAssertTrue(lease.write(.init(action: .send, lease: token, requestID: 4, text: "REVOKED_TAIL"), to: f.session).ok)
        f.session.endCodexControl()
        f.type("HUMAN_END")
        try Data().write(to: ready)
        try await f.wait { FileManager.default.fileExists(atPath: result.path) }
        let received = try Data(contentsOf: result)
        XCTAssertTrue(received.suffix(9).elementsEqual("HUMAN_END".utf8))
        XCTAssertNil(received.range(of: Data("REVOKED_TAIL".utf8)))
        XCTAssertGreaterThan(received.count, 9)
    }

    func testWorkbenchSwitchInstallsWorkingLauncherRestoresAndRevokes() async throws {
        let f = try fixture(), w = try workspace([f])
        try await f.local()
        let root = URL(fileURLWithPath: "/tmp/dlctl-settings-" + UUID().uuidString)
        let suite = "Docklark.CodexControlTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Docklark")
        let installation = CodexControlInstallation(launcher: root.appendingPathComponent("bin/docklark-cli"),
            skill: root.appendingPathComponent("skills/docklark"), executable: binary,
            packagedSkill: try CodexControlInstallation.current().packagedSkill)
        let dir = root.appendingPathComponent("socket").path, router = CodexControlRouter(windows: { [w] })
        let service = CodexControlIntegration(defaults: defaults, installation: { installation },
            makeSocket: { CodexControlSocket(directory: dir, router: router) })
        defer { service.shutdown() }
        let settings = WorkbenchSettingsController(catalog: w.store, codexControl: service)
        settings.showWindow(nil); defer { settings.close() }
        let content = try XCTUnwrap(settings.window?.contentView)
        func tree(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(tree) }
        func checkbox() throws -> NSButton {
            try XCTUnwrap(tree(content).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.Workbench.CodexTabControl" })
        }
        let pages = try XCTUnwrap(tree(content).compactMap { $0 as? NSSegmentedControl }.first)
        pages.selectedSegment = 5; XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pages.action), to: pages.target, from: pages))
        XCTAssertEqual(try checkbox().state, .off); XCTAssertFalse(service.enabled)
        try checkbox().performClick(nil)
        XCTAssertTrue(service.enabled); XCTAssertEqual(try checkbox().state, .on)
        let cli = Process(), output = Pipe()
        cli.executableURL = installation.launcher; cli.arguments = ["--help"]
        cli.standardOutput = output; cli.standardError = FileHandle.nullDevice
        try cli.run()
        try await f.wait { !cli.isRunning }
        XCTAssertEqual(cli.terminationStatus, 0)
        XCTAssertTrue(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains("docklark-cli claim"))
        service.shutdown(); service.restore(); XCTAssertTrue(service.enabled)
        _ = try await claim(router, f.session)
        try checkbox().performClick(nil)
        XCTAssertFalse(service.enabled); XCTAssertNil(f.session.codexLease)
        service.restore(); XCTAssertFalse(service.enabled)
    }
}
