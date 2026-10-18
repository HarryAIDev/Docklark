import AppKit
import CSafeFiles
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import XShellMac

@MainActor
private final class ReviewPasswords: PasswordVault {
    var accounts: [String] = []
    func password(account: String) throws -> String? { accounts.append(account); return "disposable-test-value" }
    func save(_ password: String, account: String) throws {}
    func remove(account: String) throws {}
}
@MainActor
private final class ReviewSink: TerminalViewDelegate {
    var bytes: [UInt8] = []
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes += data }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
}

@MainActor
final class TerminalReviewTests: XCTestCase {
    private func preferences() -> TerminalBehaviorSettings {
        let name = "Docklark.ReviewTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return TerminalBehaviorSettings(defaults: defaults)
    }
    private func view() -> DocklarkTerminalView {
        _ = NSApplication.shared
        return DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    }
    func testAskpassBrokerBindsCapabilityGenerationEndpointAndSingleSavedAttempt() async throws {
        let vault = ReviewPasswords()
        let profile = ConnectionProfile(name: "test", host: "entry.example", username: "tester", authentication: .password)
        let generation = UUID(), context = try SSHAskPassContext(profile: profile, generation: generation, passwords: vault)
        defer { context.close() }
        func request(capability: UUID? = nil, ticket: UUID? = nil, nonce: UUID = UUID(), prompt: String = "tester@entry.example's password:") -> SSHAskPassRequest {
            SSHAskPassRequest(capability: capability ?? context.capability, generation: ticket ?? generation, nonce: nonce, prompt: prompt, kind: nil)
        }
        let answer1 = try await context.authorize(request())
        XCTAssertNil(answer1) // Not bound to any live child yet.
        context.bind(sshPID: 12345)
        let answer2 = try await context.authorize(request(capability: UUID()))
        XCTAssertNil(answer2)
        let answer3 = try await context.authorize(request(ticket: UUID()))
        XCTAssertNil(answer3)
        let answer4 = try await context.authorize(request(prompt: "tester@other.example's password:"))?.password
        XCTAssertNil(answer4)
        XCTAssertTrue(vault.accounts.isEmpty)
        let first = request()
        let firstReply = try await context.authorize(first)
        let reply = try XCTUnwrap(firstReply)
        XCTAssertEqual(reply.password, "disposable-test-value")
        XCTAssertEqual(vault.accounts, [profile.credentialAccount])
        let answer5 = try await context.authorize(first)
        XCTAssertNil(answer5) // Replay.
        let answer6 = try await context.authorize(request())?.password
        XCTAssertNil(answer6) // Subsequent prompt must ask the user.
        XCTAssertEqual(vault.accounts.count, 1)
        context.close()
        let answer7 = try await context.authorize(request())
        XCTAssertNil(answer7)
        XCTAssertEqual(xs_validate_askpass_peer(getpid(), getppid(), getpid(), Bundle.main.executablePath), 0)
        XCTAssertFalse(context.environment.joined().contains(profile.credentialAccount))
        XCTAssertFalse(context.environment.joined().contains("disposable-test-value"))
    }
    func testConnectionResetClearsBothKittyScreensFocusAndSavedPrivateModesKeepingHistory() {
        let view = view(), sink = ReviewSink(); view.terminalDelegate = sink
        view.feed(text: "KEEP-HISTORY\r\n\u{1b}[>31u\u{1b}[?1049h\u{1b}[>31u\u{1b}[?1004h\u{1b}[?1000h\u{1b}[?1006h\u{1b}[?2004h\u{1b}[?1004s")
        XCTAssertFalse(view.keyboardEnhancementFlags.isEmpty)
        view.resetConnectionState()
        XCTAssertTrue(view.keyboardEnhancementFlags.isEmpty)
        XCTAssertTrue(String(decoding: view.getBufferAsData(), as: UTF8.self).contains("KEEP-HISTORY"))
        sink.bytes = []
        view.withTerminal { $0.setTerminalFocus(false); $0.setTerminalFocus(true) }
        XCTAssertTrue(sink.bytes.isEmpty)
        view.feed(text: "\u{1b}[?1049h\u{1b}[?1004r")
        XCTAssertTrue(view.keyboardEnhancementFlags.isEmpty)
        view.withTerminal { terminal in
            XCTAssertFalse(terminal.bracketedPasteMode); XCTAssertEqual(terminal.mouseMode, .off)
            terminal.setTerminalFocus(false)
        }
        XCTAssertTrue(sink.bytes.isEmpty)
        view.feed(text: "\u{1b}[?1049l")
    }
    func testPasteNormalizesEveryNewlineWithoutDuplicatingSubmission() {
        for text in ["a\nb\n", "a\r\nb\r\n", "a\rb\r"] {
            XCTAssertEqual(TerminalPaste.encode(text, bracketed: false, allowUnsafe: true), .encoded(Array("a\rb\r".utf8)))
            XCTAssertEqual(TerminalPaste.encode(text, bracketed: true), .encoded(Array("\u{1b}[200~a\nb\n\u{1b}[201~".utf8)))
        }
        XCTAssertEqual(TerminalPaste.encode("a\r", bracketed: false), .unsafePayload)
    }
    func testRegexAnchorsBoundariesZeroWidthAndUnicodeCoordinates() async throws {
        let view = view(); view.feed(text: "foofoo 中文😀 foo\r\nbarfoo\r\n")
        for (pattern, count) in [("^foo", 1), ("foo$", 2), ("\\bfoo\\b", 1), ("^|foo", 3), ("中文😀", 1)] {
            let value = await view.searchSnapshotAsync(pattern, options: .init(regex: true))
            let snapshot = try XCTUnwrap(value)
            XCTAssertEqual(snapshot.matches.count, count, pattern)
            XCTAssertFalse(snapshot.limited)
        }
        let unicode = view.searchSnapshot("中文😀")
        XCTAssertEqual(unicode.matches.first?.start.col, 7)
        XCTAssertEqual(unicode.matches.first?.end.col, 13)
    }
    func testPathologicalRegexHasDeadlineAndDoesNotBlockMainActor() async throws {
        let view = view(); view.feed(text: String(repeating: "a", count: 20_000) + "!\r\n")
        let start = ProcessInfo.processInfo.systemUptime
        let work = Task { await view.searchSnapshotAsync("^(a+)+$", options: .init(regex: true)) }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.5)
        let result = await work.value
        XCTAssertTrue(try XCTUnwrap(result).limited)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.5)
        let cancelled = Task { await view.searchSnapshotAsync("^(a+)+$", options: .init(regex: true)) }
        cancelled.cancel(); let discarded = await cancelled.value; XCTAssertNil(discarded)
    }
    func testKeyboardPreferencesPersistAndDoNotReplaceIMEOrEnhancedProtocols() throws {
        let view = view(), preferences = preferences(), sink = ReviewSink()
        view.keyboardDefaults = preferences.defaults; view.terminalDelegate = sink; view.canPaste = { true }
        preferences.defaults.set(true, forKey: "Docklark.Keyboard.backspaceBS")
        preferences.defaults.set(false, forKey: "Docklark.Keyboard.rightOption")
        let backspace = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
            context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51)!
        XCTAssertTrue(view.applyKeyboardPreferences(backspace)); XCTAssertEqual(sink.bytes, [8])
        view.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.applyKeyboardPreferences(backspace)); view.unmarkText()
        view.feed(text: "\u{1b}[>31u")
        XCTAssertFalse(view.applyKeyboardPreferences(backspace))
        XCTAssertThrowsError(try TerminalKeyMapping.parse("[{\"keyCode\":1,\"modifiers\":[\"wrong\"],\"text\":\"x\"}]"))
        XCTAssertEqual(try TerminalKeyMapping.parse("[]"), [])
        preferences[.autoLocal] = false; XCTAssertFalse(TerminalBehaviorSettings(defaults: preferences.defaults)[.autoLocal])
        XCTAssertFalse(preferences[.clipboardWrite]); XCTAssertFalse(preferences[.clipboardRead])
    }
    func testLocalShellIntegrationDropPathsAndDisconnectedInputGate() async throws {
        let preferences = preferences()
        let fixture = try TerminalFixture(preferences: preferences)
        addTeardownBlock { await fixture.cleanup() }
        try await fixture.local()
        fixture.type("false\r")
        try await fixture.wait { fixture.session.shellIntegration.exitStatus == 1 }
        XCTAssertNotNil(fixture.session.shellIntegration.directory)
        fixture.type("printf 'OUTPUT-MARK\\n'\r")
        try await fixture.wait { fixture.session.shellIntegration.exitStatus == 0 }
        XCTAssertTrue(fixture.session.terminal.selectLastCommandOutput())
        XCTAssertTrue(fixture.session.terminal.getSelection()?.contains("OUTPUT-MARK") == true)
        fixture.session.terminal.selectNone()
        let result = fixture.directory.appendingPathComponent("drop-result")
        fixture.type("printf '%s' ")
        let path = fixture.directory.appendingPathComponent("a '$ 中文.txt")
        XCTAssertTrue(fixture.session.handleDroppedFiles([path]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
        XCTAssertFalse(fixture.session.handleDroppedFiles([fixture.directory.appendingPathComponent("unsafe\tname")]))
        fixture.type(" > " + SessionBridge.shellQuote(result.path) + "\r")
        try await fixture.wait { (try? String(contentsOf: result, encoding: .utf8)) == path.path }
        let port = try fixture.startServer(); try await Task.sleep(for: .milliseconds(200))
        fixture.type("export AWS_PROFILE=test-review; unset SSH_AUTH_SOCK\r")
        fixture.type(fixture.connectCommand(port: port)); try await fixture.wait { fixture.session.state == .connected }
        XCTAssertEqual(fixture.session.lastManualInvocation?.environment["AWS_PROFILE"], "test-review")
        XCTAssertNil(fixture.session.lastManualInvocation?.environment["SSH_AUTH_SOCK"])
        preferences[.autoLocal] = false; fixture.session.disconnect()
        try await fixture.wait { fixture.session.state == .disconnected }
        XCTAssertFalse(fixture.session.canAcceptInput)
        fixture.session.startLocalShell(); try await fixture.wait { fixture.session.state == .local }
    }
    func testBellAndBroadcastIndicatorsAreBoundToTheirSession() throws {
        let preferences = preferences()
        let session = try SSHSession(profile: ConnectionProfile(name: "review", host: "example.invalid", username: "test"), preferences: preferences)
        session.activity.isViewed = { false }
        session.bell(source: session.terminal)
        XCTAssertTrue(session.activity.hasBell); XCTAssertTrue(session.activity.state.hasUnreadOutput)
        XCTAssertEqual(session.view.layer?.borderWidth, 3)
        session.activity.markRead(); XCTAssertFalse(session.activity.hasBell)
        var cancelled = false
        let source = UUID()
        session.broadcastSources[source] = { cancelled = true }
        let button = try XCTUnwrap(session.view.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertFalse(button.isHidden); button.performClick(nil); XCTAssertTrue(cancelled)
        session.broadcastSources.removeValue(forKey: source); XCTAssertTrue(button.isHidden)
    }
    func testOSC52IsDeniedByDefaultAndExplicitReadIsGenerationSafe() async throws {
        let preferences = preferences(), fixture = try TerminalFixture(preferences: preferences)
        addTeardownBlock { await fixture.cleanup() }
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        defer {
            board.clearContents()
            let items = saved.map { values in
                let item = NSPasteboardItem(); values.forEach { item.setData($0.1, forType: $0.0) }; return item
            }
            board.writeObjects(items)
        }
        board.clearContents(); board.setString("TEST-CLIPBOARD", forType: .string)
        let write = TerminalOscEvent(code: 52, payload: Array(("c;" + Data("REMOTE-TEST".utf8).base64EncodedString()).utf8))
        fixture.session.consumeShellEvent(write)
        XCTAssertEqual(board.string(forType: .string), "TEST-CLIPBOARD")
        preferences[.clipboardWrite] = true; fixture.session.consumeShellEvent(write)
        XCTAssertEqual(board.string(forType: .string), "REMOTE-TEST")
        try await fixture.local()
        var prompts = 0
        fixture.session.approveClipboardRead = { [weak session = fixture.session] in
            prompts += 1
            // A modal permission prompt may reenter the main loop. An old,
            // untagged delegate callback must remain denied during that prompt.
            if let session { session.clipboardCopy(source: session.terminal, content: Data("STALE-CALLBACK".utf8)) }
            XCTAssertEqual(board.string(forType: .string), "REMOTE-TEST")
            return false
        }
        fixture.session.consumeShellEvent(.init(code: 52, payload: Array("c;?".utf8)))
        XCTAssertEqual(prompts, 0)
        preferences[.clipboardRead] = true
        fixture.session.consumeShellEvent(.init(code: 52, payload: Array("c;?".utf8)))
        XCTAssertEqual(prompts, 1)
        // A normal asynchronous view callback has no connection token and is denied.
        XCTAssertNil(fixture.session.clipboardRead(source: fixture.session.terminal))
    }
    func testCustomMappingAndLeftRightOptionOnlyApplyToTerminalKeys() throws {
        let view = view(), preferences = preferences(), sink = ReviewSink()
        view.keyboardDefaults = preferences.defaults; view.terminalDelegate = sink; view.canPaste = { true }
        preferences.defaults.set(false, forKey: "Docklark.Keyboard.rightOption")
        preferences.defaults.set("[{\"keyCode\":122,\"modifiers\":[\"control\"],\"text\":\"mapped\"}]", forKey: "Docklark.Keyboard.Mappings")
        func event(code: UInt16, flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0,
                context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: code)!
        }
        XCTAssertTrue(view.applyKeyboardPreferences(event(code: 122, flags: .control)))
        XCTAssertEqual(sink.bytes, Array("mapped".utf8))
        XCTAssertFalse(view.applyKeyboardPreferences(event(code: 7, flags: [.option, .init(rawValue: 0x40)])))
        XCTAssertFalse(view.optionAsMetaKey)
        XCTAssertFalse(view.applyKeyboardPreferences(event(code: 7, flags: [.option, .init(rawValue: 0x20)])))
        XCTAssertTrue(view.optionAsMetaKey)
    }

    func testIntegrationInstallerIsOneLineAndWorksInRealBash() async throws {
        for zsh in [false, true] {
            XCTAssertFalse(ShellIntegrationScripts.command(zsh: zsh).contains("\n"))
        }
        let fixture = try TerminalFixture(preferences: preferences())
        addTeardownBlock { await fixture.cleanup() }
        try await fixture.local()
        fixture.type("/bin/bash --noprofile --norc\r")
        try await fixture.wait { fixture.output.contains("bash-") }
        fixture.session.installShellIntegration(zsh: false)
        fixture.type("printf 'BASH-INTEGRATION-OK\\n'; false\r")
        try await fixture.wait { fixture.session.shellIntegration.exitStatus == 1 && fixture.output.contains("BASH-INTEGRATION-OK") }
        XCTAssertTrue(fixture.session.terminal.selectLastCommandOutput())
        XCTAssertTrue(fixture.session.terminal.getSelection()?.contains("BASH-INTEGRATION-OK") == true)
    }

    func testAsynchronousHighlightCacheKeepsUnchangedRowsAndBoundsRetainedMatches() async throws {
        let view = view(); view.feed(text: String(repeating: "target\r\n", count: 200))
        let value = await view.searchSnapshotAsync("target")
        let snapshot = try XCTUnwrap(value)
        XCTAssertTrue(view.setSearchHighlights(snapshot, current: 0, palette: SearchColorSettings.shared.palette))
        view.feed(text: "unrelated output\r\n")
        XCTAssertEqual(view.searchHighlightSummary.total, 200)
        XCTAssertEqual(view.searchHighlightSummary.current, 0)
        view.feed(text: "target\r\n")
        let next = await view.searchSnapshotAsync("target")
        XCTAssertEqual(next?.matches.count, 201)
        // Two appended logical lines plus the new trailing blank line.
        XCTAssertLessThanOrEqual(view.withTerminal { _ in view.search.lastHighlightRecomputedLineCount }, 3)
        view.feed(text: String(repeating: String(repeating: "t ", count: 30) + "\r\n", count: 3000))
        for _ in 0..<3 {
            let many = await view.searchSnapshotAsync("t")
            XCTAssertLessThanOrEqual(try XCTUnwrap(many).matches.count, 50_000)
            XCTAssertTrue(many?.limited == true)
        }
    }

    func testCommandNavigationStepsOnePromptAtATimeWithoutSelectingText() {
        let view = view()
        let command = "\u{1b}]133;A\u{7}prompt \u{1b}]133;B\u{7}command\r\n\u{1b}]133;C\u{7}output\r\n\u{1b}]133;D;0\u{7}"
        view.feed(text: String(repeating: command, count: 100))
        let start = view.terminalStateSnapshot().viewportRow
        view.revealSemanticPrompt(backward: true)
        let first = view.terminalStateSnapshot().viewportRow
        XCTAssertLessThan(first, start)
        view.revealSemanticPrompt(backward: true)
        let second = view.terminalStateSnapshot().viewportRow
        XCTAssertEqual(first - second, 2)
        view.revealSemanticPrompt(backward: false)
        XCTAssertEqual(view.terminalStateSnapshot().viewportRow, first)
        XCTAssertFalse(view.selectionActive)
    }

}
