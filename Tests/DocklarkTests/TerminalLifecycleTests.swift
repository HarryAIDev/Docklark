import AppKit
import Darwin
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import Docklark

@MainActor
final class TerminalFixture {
    let directory: URL
    let session: SSHSession
    let window: DocklarkWindow
    var server: Process?
    init(preferences: TerminalBehaviorSettings = .shared) throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-terminal-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try "PROMPT='DOCKLARK_READY> '\nRPROMPT=''\nHISTFILE=''\n".write(to: directory.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let binary = Bundle(for: TerminalLifecycleTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Docklark")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw ConfigurationError("Build Docklark before PTY tests: \(binary.path)") }
        session = try SSHSession(profile: ConnectionProfile(name: "原收藏", host: "127.0.0.1", port: 1, username: NSUserName()),
            helperExecutable: binary.path, environment: ["HOME": directory.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color"], preferences: preferences)
        window = DocklarkWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = session.view
        session.ownerWindow = window; window.makeFirstResponder(session.terminal)
    }
    func cleanup() async {
        session.close()
        for _ in 0..<150 where session.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        window.close()
        if let server, server.isRunning { server.terminate(); server.waitUntilExit() }
        try? FileManager.default.removeItem(at: directory)
    }
    func wait(_ predicate: () -> Bool, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), "PTY output: \(output.suffix(1800))", file: file, line: line)
        if !predicate() { throw ConfigurationError("PTY test timed out") }
    }
    var output: String { String(decoding: session.terminal.getBufferAsData(), as: UTF8.self) }
    func type(_ text: String) { session.send(source: session.terminal, data: Array(text.utf8)[...]) }
    func key(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = []) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code)!
        if !window.routeShortcut(event, isKeyWindow: true) { session.terminal.keyDown(with: event) }
        let release = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code)!
        _ = window.routeKeyRelease(release, isKeyWindow: true)
    }
    func local() async throws {
        session.startLocalShell(); try await wait { output.contains("DOCKLARK_READY>") }
    }
    func waitForInteractiveShell() async throws {
        let prefix = "DOCKLARK_SHELL_", suffix = UUID().uuidString + "> "
        // Split the literal so terminal echo cannot satisfy the readiness check.
        // SSH's LocalCommand callback may arrive before the remote shell starts.
        type("PROMPT=\(SessionBridge.shellQuote(prefix))\(SessionBridge.shellQuote(suffix)); RPROMPT=''\r")
        try await wait { output.contains(prefix + suffix) }
    }
    func startServer(forceCommand: Bool = true, sftp: Bool = false, shellStartupDelay: TimeInterval = 0,
                     shellScript: URL? = nil) throws -> Int {
        for name in ["host", "identity"] {
            let keygen = Process(); keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            keygen.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", directory.appendingPathComponent(name).path]
            keygen.standardOutput = FileHandle.nullDevice; keygen.standardError = FileHandle.nullDevice
            try keygen.run(); keygen.waitUntilExit(); XCTAssertEqual(keygen.terminationStatus, 0)
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        XCTAssertEqual(bound, 0)
        _ = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = Int(UInt16(bigEndian: address.sin_port))
        // Release the reservation before sshd binds. These files and keys are
        // disposable and never touch the user's ssh config or known_hosts.
        Darwin.close(fd)
        let remoteShell = shellScript.map { "/bin/sh " + SessionBridge.shellQuote($0.path) }
            ?? (shellStartupDelay > 0 ? "/bin/sleep \(shellStartupDelay); exec /bin/zsh -f" : "/bin/zsh -f")
        let config = """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(directory.path)/host
        PidFile \(directory.path)/sshd.pid
        AuthorizedKeysFile \(directory.path)/identity.pub
        StrictModes no
        UsePAM no
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        LogLevel ERROR
        \(sftp ? "Subsystem sftp internal-sftp" : "")
        \(forceCommand ? "ForceCommand \(remoteShell)" : "")
        """
        let path = directory.appendingPathComponent("sshd_config")
        try config.write(to: path, atomically: true, encoding: .utf8)
        let server = Process(); server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        server.arguments = ["-D", "-e", "-f", path.path]
        server.standardOutput = FileHandle.nullDevice; server.standardError = FileHandle.nullDevice
        try server.run(); self.server = server; return port
    }
    func connectCommand(port: Int) -> String {
        let arguments = ["ssh", "-F", "/dev/null", "-o", "StrictHostKeyChecking=no", "-o", "IdentitiesOnly=yes",
            "-o", "UserKnownHostsFile=\(directory.path)/known_hosts", "-i", directory.appendingPathComponent("identity").path,
            "-p", String(port), "\(NSUserName())@127.0.0.1"]
        return arguments.map(SessionBridge.shellQuote).joined(separator: " ") + "\r"
    }
}

@MainActor
final class TerminalLifecycleTests: XCTestCase {
    private func fixture() throws -> TerminalFixture {
        let fixture = try TerminalFixture()
        addTeardownBlock { await fixture.cleanup() }; return fixture
    }
    func testDuplicateManualSSHUsesItsEntryAndAnIndependentProcess() async throws {
        let f = try fixture(); try await f.local()
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        let copy = try f.session.makeDuplicate()
        addTeardownBlock { @MainActor in
            copy.close()
            for _ in 0..<150 where copy.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertNotEqual(copy.id, f.session.id); XCTAssertEqual(copy.profile.id, f.session.profile.id)
        XCTAssertEqual(copy.lastManualInvocation, f.session.lastManualInvocation)
        XCTAssertFalse(copy.isRunning)
        copy.start(); try await f.wait { copy.state == .connected }
        XCTAssertEqual(copy.resourceMonitorTarget?.port, port)
        XCTAssertNotEqual(copy.inputGeneration, f.session.inputGeneration)
        XCTAssertNotEqual(copy.connectionChannel?.target.socketPath, f.session.connectionChannel?.target.socketPath)
        copy.close(); try await f.wait { copy.state == .closed }
        XCTAssertEqual(f.session.state, .connected); XCTAssertTrue(f.session.canSendCommands)
    }
    func testDuplicateLocalShellRetainsWorkingDirectory() async throws {
        let f = try fixture(); try await f.local()
        let subdirectory = f.directory.appendingPathComponent("working")
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
        f.type("cd \(SessionBridge.shellQuote(subdirectory.path)); printf READY > changed-directory\r")
        try await f.wait { FileManager.default.fileExists(atPath: subdirectory.appendingPathComponent("changed-directory").path) }
        let copy = try f.session.makeDuplicate()
        addTeardownBlock { @MainActor in
            copy.close()
            for _ in 0..<150 where copy.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        }
        copy.startLocalShell()
        try await f.wait { copy.canSendCommands && String(decoding: copy.terminal.getBufferAsData(), as: UTF8.self).contains("DOCKLARK_READY>") }
        XCTAssertTrue(copy.sendCommand("pwd > duplicate-directory", execute: true))
        let result = subdirectory.appendingPathComponent("duplicate-directory")
        try await f.wait { FileManager.default.fileExists(atPath: result.path) }
        let actual = try String(contentsOf: result, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(URL(fileURLWithPath: actual).resolvingSymlinksInPath(), subdirectory.resolvingSymlinksInPath())
        XCTAssertEqual(f.session.state, .local)
    }
    func testInterruptKeysCancelDraftAndForegroundJobsInLocalAndLoopbackSSH() async throws {
        for remote in [false, true] {
            let f = try fixture(); try await f.local()
            if remote {
                // Exercise the gap between SSH authentication and an interactive shell.
                let port = try f.startServer(shellStartupDelay: 0.5); try await Task.sleep(for: .milliseconds(200))
                f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
            }
            try await f.waitForInteractiveShell()
            for (name, flags) in [("control", NSEvent.ModifierFlags.control), ("command", .command)] {
                let canceled = f.directory.appendingPathComponent("cancelled-\(name)")
                let result = f.directory.appendingPathComponent("result-\(name)")
                f.type("printf BAD > \(SessionBridge.shellQuote(canceled.path))")
                f.key("c", code: 8, flags: flags)
                f.type("printf GOOD > \(SessionBridge.shellQuote(result.path))\r")
                try await f.wait { FileManager.default.fileExists(atPath: result.path) }
                XCTAssertFalse(FileManager.default.fileExists(atPath: canceled.path))
                let log = f.directory.appendingPathComponent("stream.log")
                let marker = "OBSERVED_STREAM_DATA_\(name)_\(remote)"
                try "\(marker)\n".write(to: log, atomically: true, encoding: .utf8)
                for (jobID, job) in ["sleep 30", "tail -f \(SessionBridge.shellQuote(log.path))"].enumerated() {
                    let ready = f.directory.appendingPathComponent("ready-\(name)-\(jobID)")
                    let resumed = f.directory.appendingPathComponent("resumed-\(name)-\(jobID)")
                    f.type("printf READY > \(SessionBridge.shellQuote(ready.path)); \(job)\r")
                    try await f.wait { FileManager.default.fileExists(atPath: ready.path) }
                    if jobID == 1 { try await f.wait { f.output.contains(marker) } }
                    else { try await Task.sleep(for: .milliseconds(100)) }
                    f.key("c", code: 8, flags: flags)
                    f.type("printf OK > \(SessionBridge.shellQuote(resumed.path))\r")
                    try await f.wait { FileManager.default.fileExists(atPath: resumed.path) }
                    XCTAssertEqual(f.session.state, remote ? .connected : .local)
                    XCTAssertTrue(f.session.canSendCommands)
                }
            }
        }
    }
    func testRealVimHomeEndInNormalAndInsertMode() async throws {
        for remote in [false, true] {
            let f = try fixture(); try await f.local()
            if remote {
                let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
                f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
            }
            for path in 0..<3 {
                let line = "    alpha beta 中文 gamma " + String(repeating: "delta ", count: 28) + "omega"
                let file = f.directory.appendingPathComponent("vim-\(path).txt")
                try (line + "\n").write(to: file, atomically: true, encoding: .utf8)
                f.type("vim -Nu NONE -n -i NONE -N \(SessionBridge.shellQuote(file.path))\r")
                try await f.wait { f.output.contains("alpha beta") }
                try await Task.sleep(for: .milliseconds(120))
                func navigation(home: Bool) {
                    let scalar = path == 2 ? (home ? NSLeftArrowFunctionKey : NSRightArrowFunctionKey) : (home ? NSHomeFunctionKey : NSEndFunctionKey)
                    let code: UInt16 = path == 0 ? (home ? 115 : 119) : (home ? 123 : 124)
                    f.key(String(UnicodeScalar(scalar)!), code: code, flags: path == 2 ? .command : [.numericPad, .function])
                }
                f.type("3w")
                navigation(home: false); f.type("aZ\u{1b}")
                navigation(home: true); f.type("iY")
                navigation(home: false); f.type("X")
                navigation(home: true); f.type("W\u{1b}:wq\r")
                try await f.wait { (try? String(contentsOf: file, encoding: .utf8)) == "WY" + line + "ZX\n" }
            }
            f.session.close(); try await f.wait { f.session.state == .closed }
        }
    }
    func testNumericKeypadTypesDigitsInRealZshAndVimWithLegacyPreference() async throws {
        let f = try fixture()
        let name = "Docklark.KeypadPTY.\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("application", forKey: "Docklark.Keyboard.KeypadMode")
        f.session.terminal.keyboardDefaults = defaults
        try await f.local()
        func digits() {
            for (text, code) in [("0", UInt16(82)), ("1",83), ("2",84), ("3",85), ("4",86),
                                 ("5",87), ("6",88), ("7",89), ("8",91), ("9",92)] {
                f.key(text, code: code, flags: .numericPad)
            }
        }
        let shellFile = f.directory.appendingPathComponent("keypad-shell.txt")
        // Force the exact remote mode that previously exposed ESC O p...y.
        f.type("printf '\\033='; printf 'KEYPAD_READY\\n'\r")
        try await f.wait { f.session.terminal.withTerminal { $0.applicationKeypad } }
        try await Task.sleep(for: .milliseconds(120))
        f.type("printf '%s\\n' '"); digits()
        f.type("' > \(SessionBridge.shellQuote(shellFile.path))")
        f.key("\u{03}", code: 76, flags: .numericPad)
        try await f.wait { (try? String(contentsOf: shellFile, encoding: .utf8)) == "0123456789\n" }
        let file = f.directory.appendingPathComponent("keypad-vim.txt")
        f.type("vim -Nu NONE -n -i NONE -N \(SessionBridge.shellQuote(file.path))\r")
        try await f.wait { f.session.terminal.withTerminal { $0.applicationCursor } }
        try await Task.sleep(for: .milliseconds(120))
        f.type("i"); digits(); f.type("\u{1b}:wq\r")
        try await f.wait { (try? String(contentsOf: file, encoding: .utf8)) == "0123456789\n" }
    }
    func testAcceleratedArrowsEditLongLinesInRealZshAndVim() async throws {
        let f = try fixture(); try await f.local()
        func hold(_ scalar: Int, code: UInt16, repeats: [TimeInterval]) {
            let text = String(UnicodeScalar(scalar)!)
            for (index, time) in ([0] + repeats).enumerated() {
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                    timestamp: time, windowNumber: f.window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: index > 0, keyCode: code)!
                XCTAssertTrue(f.window.routeShortcut(event, isKeyWindow: true))
            }
            let release = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [.numericPad, .function],
                timestamp: (repeats.last ?? 0) + 0.01, windowNumber: f.window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
            XCTAssertTrue(f.window.routeKeyRelease(release, isKeyWindow: true))
        }
        func capture(_ name: String) async throws {
            guard let path = UITestEvidence.directory else { return }
            let directory = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            f.session.terminal.suspendsRenderingWhenNotVisible = false
            f.window.makeKeyAndOrderFront(nil); f.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
            f.session.terminal.frameTick()
            f.session.terminal.drawMetalFrameNow()
            f.window.contentView?.displayIfNeeded()
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(f.window.windowNumber), directory.appendingPathComponent(name + ".png").path]
            try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
        }
        f.type("bindkey -e\r")
        // Wait until ZLE has re-entered raw input before sending a line longer than MAX_CANON.
        try await f.wait { f.output.components(separatedBy: "DOCKLARK_READY>").count >= 3 }
        let payload = String(repeating: "0123456789", count: 160)
        let prefix = "print -r -- '", shellFile = f.directory.appendingPathComponent("draft.txt")
        f.type(prefix + payload + "'")
        try await f.wait { f.output.contains("01234567890123456789") }
        f.type("\u{01}")
        hold(NSRightArrowFunctionKey, code: 124, repeats: [2, 3, 5, 20, 30, 50]) // 59 columns in total with the 16x cap.
        f.type("MARK")
        try await capture("arrow-long-line-zsh")
        f.type("\u{05} > \(SessionBridge.shellQuote(shellFile.path))\r")
        let offset = 59 - prefix.count
        let expected = String(payload.prefix(offset)) + "MARK" + String(payload.dropFirst(offset)) + "\n"
        try await f.wait { (try? String(contentsOf: shellFile, encoding: .utf8)) == expected }
        for insert in [false, true] {
            let file = f.directory.appendingPathComponent("arrow-vim-\(insert).txt")
            try (payload + "\n").write(to: file, atomically: true, encoding: .utf8)
            f.type("vim -Nu NONE -n -i NONE -N \(SessionBridge.shellQuote(file.path))\r")
            try await f.wait { f.session.terminal.withTerminal { $0.applicationCursor } }
            try await Task.sleep(for: .milliseconds(120))
            if insert { f.type("i") }
            hold(NSRightArrowFunctionKey, code: 124, repeats: [2, 3, 5]) // 11 columns.
            hold(NSLeftArrowFunctionKey, code: 123, repeats: [2]) // Back 3 columns.
            f.type((insert ? "" : "i") + "MARK")
            try await capture("arrow-long-line-vim-\(insert ? "insert" : "normal")")
            f.type("\u{1b}:wq\r")
            let edited = String(payload.prefix(8)) + "MARK" + String(payload.dropFirst(8)) + "\n"
            try await f.wait { (try? String(contentsOf: file, encoding: .utf8)) == edited }
            try await f.wait { !f.session.terminal.withTerminal { $0.applicationCursor } }
        }
    }
    func testRealVimInsertViaApplicationRoutingInLocalAndLoopbackSSH() async throws {
        for remote in [false, true] {
            let f = try fixture(); try await f.local()
            if remote {
                let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
                f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
            }
            let file = f.directory.appendingPathComponent("insert.txt")
            try "before\n".write(to: file, atomically: true, encoding: .utf8)
            f.type("vim -Nu NONE -n -i NONE -N \(SessionBridge.shellQuote(file.path))\r")
            try await f.wait { f.output.contains("before") }
            try await Task.sleep(for: .milliseconds(120))
            let text = String(UnicodeScalar(NSHelpFunctionKey)!)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.help, .numericPad, .function],
                    timestamp: 0, windowNumber: f.window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: 114))
                XCTAssertTrue(DocklarkApplication.routeTerminalInsert(event, window: f.window, isKeyWindow: true))
            }
            f.type("NEW\u{1b}:wq\r")
            try await f.wait { (try? String(contentsOf: file, encoding: .utf8)) == "NEWbefore\n" }
            f.session.close(); try await f.wait { f.session.state == .closed }
        }
    }
    func testRealZshAndBashKeepPromptAndDraftThroughResize() async throws {
        for bash in [false, true] {
            let f = try fixture(); try await f.local()
            if bash { f.type("/bin/bash --noprofile --norc\r") }
            let prompt = "Docklark-long-host-Precision-Tower-3620:~# "
            let ready = f.directory.appendingPathComponent("prompt-ready")
            f.type("PS1='\(prompt)'; printf READY > \(SessionBridge.shellQuote(ready.path))\r")
            try await f.wait { (try? String(contentsOf: ready, encoding: .utf8)) == "READY" }
            let draft = "printf '%s' abcdefghijklmnopqrstuvwxyz > resize-result"
            f.type(draft)
            for width in [320.0, 550, 1280] {
                f.window.setContentSize(NSSize(width: width, height: 500)); f.window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(160))
            }
            try await f.wait { f.output.split(separator: "\n").last.map(String.init)?.contains(prompt + draft) == true }
            f.type("\r")
            let result = f.directory.appendingPathComponent("resize-result")
            try await f.wait { (try? String(contentsOf: result, encoding: .utf8)) == "abcdefghijklmnopqrstuvwxyz" }
        }
    }
    func testFilledColoredPromptHistorySurvivesInteractiveResizeAndInput() async throws {
        for (bash, remote) in [(false, false), (true, false), (true, true)] {
            let f = try fixture(); try await f.local()
            f.session.terminal.suspendsRenderingWhenNotVisible = false
            f.window.makeKeyAndOrderFront(nil)
            if remote {
                let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
                f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
            }
            if bash { f.type("HISTFILE=/dev/null /bin/bash --noprofile --norc\r") }
            let plain = "[root@lab-dashboard-test ~ 09:49:26]# "
            // macOS bash 3.2/readline miscounts nonprinting SGRs when this
            // prompt wraps, even emitting ESC [ CR [ 0 m at 35 columns.
            // Color outside PS1 so readline measures only printable cells.
            // The prompt remains colored; zsh also exercises mixed inline SGRs.
            let ps1 = bash ? plain : "%F{red}[%B%F{yellow}root@lab-dashboard-test ~ 09:49:26%b%F{cyan}]# %f"
            let colorCommand = bash ? "PROMPT_COMMAND=" + SessionBridge.shellQuote("printf '\\033[0;1;33m'") + "; " : ""
            let ready = f.directory.appendingPathComponent("colored-ready")
            f.type("HISTFILE=/dev/null; cd \(SessionBridge.shellQuote(f.directory.path)); PS1=\(SessionBridge.shellQuote(ps1)); \(colorCommand)printf '\\nRESIZE_HISTORY_BEGIN\\n'; printf READY > colored-ready\r")
            try await f.wait { (try? String(contentsOf: ready, encoding: .utf8)) == "READY" }
            func historyTail() -> [String] {
                let lines = f.output.components(separatedBy: "\n")
                guard let start = lines.lastIndex(of: "RESIZE_HISTORY_BEGIN") else { return [] }
                var tail = Array(lines.dropFirst(start + 1))
                while tail.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { tail.removeLast() }
                return tail
            }
            var lastOutputAt = ContinuousClock.now
            f.session.onOutputChanged = { lastOutputAt = .now }
            func inputRowIsReady(_ input: String) -> Bool {
                let terminal = f.session.terminal, screen = terminal.terminalStateSnapshot(), text = plain + input
                let columns = Int(terminal.getEffectiveWidth(size: terminal.frame.size) / terminal.cellDimension.width)
                // A correct intermediate row can appear before the final redraw
                // bytes. Require a short quiet interval after the last update too.
                guard columns > 0, terminal.terminalDimensions.cols == columns,
                      lastOutputAt.duration(to: .now) >= .milliseconds(80) else { return false }
                let rowCount = (text.count + columns - 1) / columns
                let firstRow = screen.cursor.row - rowCount + 1
                guard firstRow >= 0, screen.visibleRows.indices.contains(screen.cursor.row),
                      screen.cursor.col == (text.count - 1) % columns + 1 else { return false }
                return screen.visibleRows[firstRow...screen.cursor.row].map(\.text).joined() == text
            }
            f.type(String(repeating: "\r", count: 60))
            try await f.wait { historyTail() == Array(repeating: plain, count: 61) && inputRowIsReady("") }
            let before = historyTail()
            XCTAssertEqual(before, Array(repeating: plain, count: 61))
            let promptStyle = f.session.terminal.withTerminal { $0.buffer.lines[$0.buffer.yBase + $0.buffer.y][1].attribute }
            XCTAssertEqual(promptStyle.fg, .ansi256(code: 3), "The fixture must still render a colored prompt")
            var observedColumns = Set<Int>()
            f.session.terminal.beginInteractiveResize()
            for width in Array(stride(from: 800.0, through: 280, by: -40)) + Array(stride(from: 280.0, through: 1280, by: 40)) {
                f.window.setContentSize(NSSize(width: width, height: 500)); f.window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                // A frame/PTY/SSH repaint is asynchronous. Advance from observed
                // grid and wrapped prompt state, not a machine-speed assumption.
                try await f.wait { inputRowIsReady("") }
                observedColumns.insert(f.session.terminal.terminalDimensions.cols)
            }
            f.session.terminal.endInteractiveResize()
            XCTAssertGreaterThan(observedColumns.count, 8, "Intermediate frame resizes must reach the terminal during the gesture")
            try await f.wait { inputRowIsReady("") && historyTail() == before }
            XCTAssertEqual(historyTail(), before, "bash=\(bash) remote=\(remote)")
            let draft = "printf '%s' resize-ok > resize-result"
            let result = f.directory.appendingPathComponent("resize-result")
            let expectedTail = Array(before.dropLast()) + [plain + draft, plain]
            f.type(draft)
            try await f.wait { inputRowIsReady(draft) }
            f.session.terminal.beginInteractiveResize()
            for (index, width) in [900.0, 360, 700, 280, 1280].enumerated() {
                f.window.setContentSize(NSSize(width: width, height: 500)); f.window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(60))
                try await f.wait { inputRowIsReady(index <= 2 ? draft : "") }
                if index == 2 {
                    // 60 ms is a drag cadence, not an SSH/readline acknowledgement.
                    // The client can already be wide while the shell still paints the
                    // previous narrow prompt. Execute only after that repaint finishes,
                    // and keep the gesture active until the command is acknowledged.
                    f.type("\r")
                    try await f.wait {
                        (try? String(contentsOf: result, encoding: .utf8)) == "resize-ok"
                            && historyTail() == expectedTail && inputRowIsReady("")
                    }
                }
            }
            f.session.terminal.endInteractiveResize()
            try await Task.sleep(for: .milliseconds(150))
            try await f.wait { (try? String(contentsOf: result, encoding: .utf8)) == "resize-ok" }
            try await f.wait { historyTail() == expectedTail }
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(historyTail(), expectedTail)
            let screen = f.session.terminal.terminalStateSnapshot()
            let occupiedRows = screen.cursor.row + 1
            XCTAssertEqual(Array(screen.visibleRows.prefix(occupiedRows).map(\.text)), Array(expectedTail.suffix(occupiedRows)))
            XCTAssertTrue(screen.visibleRows.dropFirst(occupiedRows).allSatisfy { $0.text.trimmingCharacters(in: .whitespaces).isEmpty })
            XCTAssertEqual(screen.cursor.col, plain.count)
            XCTAssertEqual(f.session.terminal.withTerminal { $0.buffer.lines[$0.buffer.yBase + $0.buffer.y][1].attribute }, promptStyle)
            if let path = UITestEvidence.directory {
                let directory = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                f.session.terminal.drawMetalFrameNow()
                f.window.contentView?.displayIfNeeded()
                let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l", String(f.window.windowNumber),
                    directory.appendingPathComponent("pty-after-resize-\(bash ? "bash" : "zsh")-\(remote ? "ssh" : "local").png").path]
                try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
            }
        }
    }
    func testRealPTYResizeAndLessExitRestoreTheShell() async throws {
        let f = try fixture(); try await f.local()
        for (index, size) in [NSSize(width: 620, height: 320), NSSize(width: 980, height: 540)].enumerated() {
            f.window.setContentSize(size); f.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            let file = f.directory.appendingPathComponent("size-\(index)")
            f.type("stty size > \(SessionBridge.shellQuote(file.path))\r")
            try await f.wait { FileManager.default.fileExists(atPath: file.path) }
            let dimensions = f.session.terminal.terminalDimensions
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "\(dimensions.rows) \(dimensions.cols)")
        }
        let text = f.directory.appendingPathComponent("pager.txt")
        try (0..<200).map { String(format: "line %03d 中文\n", $0) }.joined().write(to: text, atomically: true, encoding: .utf8)
        f.type("/usr/bin/less -R \(SessionBridge.shellQuote(text.path))\r")
        try await f.wait { f.output.contains("line 000") }
        f.key(String(UnicodeScalar(NSPageDownFunctionKey)!), code: 121, flags: [.numericPad, .function])
        try await f.wait { !f.output.contains("line 000") && f.output.contains("line 030") }
        f.type("q")
        try await f.wait { f.output.contains("DOCKLARK_READY>") }
        let result = f.directory.appendingPathComponent("after-less")
        f.type("printf OK > \(SessionBridge.shellQuote(result.path))\r")
        try await f.wait { (try? String(contentsOf: result, encoding: .utf8)) == "OK" }
    }
    func testFailedProfileFallsBackThenManualSSHTracksTargetAndReconnects() async throws {
        let f = try fixture(), id = f.session.id, terminal = f.session.terminal
        var finished = 0; f.session.onFinished = { finished += 1 }
        f.session.start()
        try await f.wait { f.session.state == .local && f.output.contains("DOCKLARK_READY>") }
        XCTAssertEqual(finished, 0); XCTAssertTrue(f.session.terminal === terminal)
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port))
        try await f.wait { f.session.state == .connected }
        XCTAssertTrue(f.session.endpointLabel.contains(String(port))); XCTAssertEqual(f.session.id, id)
        XCTAssertNotNil(f.session.lastManualInvocation); XCTAssertEqual(f.session.configuration.port, 1)
        XCTAssertEqual(f.session.resourceMonitorTarget?.port, port)
        XCTAssertEqual(f.session.sftpEndpoint?.port, port)
        XCTAssertEqual(f.session.sftpEndpoint?.generation, f.session.inputGeneration)
        XCTAssertTrue(f.session.canOpenSFTP)
        f.type("exit\r")
        try await f.wait { f.session.state == .local }
        f.type("printf KEPT > returned-to-original-directory\r")
        try await f.wait { FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("returned-to-original-directory").path) }
        f.session.reconnect(); try await f.wait { f.session.state == .connected }
        XCTAssertEqual(f.session.id, id); XCTAssertTrue(f.session.terminal === terminal)
        f.session.disconnect(); try await f.wait { f.session.state == .local }
        XCTAssertNil(f.session.resourceMonitorTarget); XCTAssertNil(f.session.sftpEndpoint)
        XCTAssertFalse(f.session.canOpenSFTP)
        XCTAssertEqual(finished, 0)
        f.session.close(); try await f.wait { f.session.state == .closed }
        XCTAssertEqual(finished, 1); XCTAssertFalse(f.session.isRunning)
    }
    func testRemoteProcessFailureReturnsLocalAndLocalExitFinishesTab() async throws {
        let f = try fixture(); try await f.local()
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        let generation = f.session.inputGeneration
        f.type("kill -KILL $$\r")
        try await f.wait { f.session.state == .local }
        XCTAssertNotEqual(f.session.inputGeneration, generation); XCTAssertTrue(f.session.canAcceptInput)
        f.type("exit\r"); try await f.wait { f.session.state == .closed }
        XCTAssertFalse(f.session.isRunning)
        f.session.start(); f.session.reconnect(); f.session.startLocalShell()
        XCTAssertEqual(f.session.state, .closed); XCTAssertFalse(f.session.isRunning)
    }
    func testTransferCancellationNeverWritesToLocalAndNextConnectionHasFreshEngine() async throws {
        let f = try fixture(); try await f.local()
        let port = try f.startServer(); try await Task.sleep(for: .milliseconds(200))
        f.type(f.connectCommand(port: port)); try await f.wait { f.session.state == .connected }
        var allowCancellation = false, cancellationRequests = 0
        f.session.approveTransferCancellation = { cancellationRequests += 1; return allowCancellation }
        let header = ZCodec.header(ZHeader(.rqinit)).map { String(format: "\\%03o", $0) }.joined()
        for attempt in 0..<2 {
            let flags: NSEvent.ModifierFlags = attempt == 0 ? .control : .command
            f.type("stty raw -echo; printf '\(header)'; sleep 10\r")
            try await f.wait { f.session.isTransferring }
            XCTAssertFalse(f.session.canAcceptInput); XCTAssertFalse(f.session.canSendCommands)
            let generation = f.session.inputGeneration
            // Ctrl-C now uses the same confirmation as the transfer window. A
            // refusal must keep the batch and generation, with ordinary input blocked.
            allowCancellation = false
            f.key("c", code: 8, flags: flags)
            XCTAssertEqual(cancellationRequests, attempt * 2 + 1)
            XCTAssertTrue(f.session.isTransferring)
            XCTAssertEqual(f.session.state, .connected)
            XCTAssertEqual(f.session.inputGeneration, generation)
            XCTAssertFalse(f.session.canAcceptInput); XCTAssertFalse(f.session.canSendCommands)
            // Approval cancels through the key route itself; do not cancel twice
            // or expect the transfer to remain active after the accepted key.
            allowCancellation = true
            f.key("c", code: 8, flags: flags)
            XCTAssertEqual(cancellationRequests, attempt * 2 + 2)
            try await f.wait { f.session.state == .local }
            XCTAssertFalse(f.session.isTransferring)
            XCTAssertNotEqual(f.session.inputGeneration, generation)
            XCTAssertTrue(f.session.canAcceptInput); XCTAssertTrue(f.session.canSendCommands)
            XCTAssertFalse(f.session.cancelTransfer())
            XCTAssertEqual(cancellationRequests, attempt * 2 + 2)
            f.type("printf CLEAN > after-transfer-\(attempt)\r")
            try await f.wait { FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("after-transfer-\(attempt)").path) }
            if attempt == 0 {
                f.session.reconnect(); try await f.wait { f.session.state == .connected }
                XCTAssertFalse(f.session.isTransferring); XCTAssertTrue(f.session.canUpload)
            }
        }
    }
    func testComposerSubmitsClearsKeepsFocusAndInvalidatesOnTargetChange() async throws {
        let f = try fixture()
        let store = CatalogStore(url: f.directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        defer { workspace.window?.close() }
        var layout = workspace.layout; layout.insert(f.session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(f.session))
        let pane = try XCTUnwrap(workspace.panes[layout.activePane])
        try await f.local()
        workspace.window?.makeFirstResponder(pane.composer)
        pane.composer.string = "printf COMPOSED > composer-result"
        pane.sendComposer()
        XCTAssertEqual(pane.composer.string, ""); XCTAssertTrue(workspace.window?.firstResponder === pane.composer)
        try await f.wait { FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("composer-result").path) }
        pane.composer.string = "printf A > first-line\nprintf B > second-line"
        pane.sendComposer()
        try await f.wait { FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("second-line").path) }
        XCTAssertEqual(try String(contentsOf: f.directory.appendingPathComponent("first-line"), encoding: .utf8), "A")
        pane.composer.string = "old-target-draft"
        f.session.reconnect()
        XCTAssertEqual(pane.composer.string, "")
        try await f.wait { f.session.state == .local }
        f.session.close(); try await f.wait { f.session.state == .closed }
    }
}
