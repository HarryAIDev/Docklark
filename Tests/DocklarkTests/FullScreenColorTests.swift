import AppKit
import SessionCore
import XCTest
@testable import Docklark
@testable import SwiftTerm

private final class ColorReplyRecorder: TerminalDelegate {
    private(set) var reply = ""

    func send(source: Terminal, data: ArraySlice<UInt8>) {
        reply += String(decoding: data, as: UTF8.self)
    }

    func exchange(_ text: String, with terminal: Terminal) -> String {
        reply = ""
        terminal.feed(text: text)
        return reply
    }
}

@MainActor
final class FullScreenColorTests: XCTestCase {
    func testFullScreenPreferenceChangesRepliesWithoutChangingColors() {
        let recorder = ColorReplyRecorder()
        let terminal = Terminal(delegate: recorder)
        let esc = "\u{1b}", end = "\u{1b}\\"
        let backgroundQuery = "\(esc)]11;?\u{7}"
        let schemeQuery = "\(esc)[?996n"
        let dark = "\(esc)[?997;1n", light = "\(esc)[?997;2n"
        let white = "\(esc)]11;rgb:ffff/ffff/ffff\(end)"
        terminal.foregroundColor = Color(red: 0xdddd, green: 0xeeee, blue: 0xffff)
        terminal.backgroundColor = Color(red: 0x1111, green: 0x2222, blue: 0x3333)
        let actual = "\(esc)]11;rgb:1111/2222/3333\(end)"

        func exchange(_ text: String) -> String { recorder.exchange(text, with: terminal) }
        XCTAssertEqual(exchange("\(esc)[?1049h" + backgroundQuery + schemeQuery), actual + dark)
        terminal.prefersLightAlternateScreen = true
        XCTAssertEqual(exchange("\(esc)]10;?;?\u{7}" + schemeQuery),
                       "\(esc)]10;rgb:dddd/eeee/ffff\(end)" + white + light)
        XCTAssertEqual(exchange("\(esc)[?2031h\(esc)[?1049l" + backgroundQuery), dark + actual)
        XCTAssertEqual(exchange("\(esc)[?1049h"), light)
        XCTAssertEqual(exchange("\(esc)]11;#456789\u{7}" + backgroundQuery), white)
        XCTAssertEqual(terminal.backgroundColor, Color(red: 0x4545, green: 0x6767, blue: 0x8989))
        XCTAssertEqual(exchange("\(esc)[?1049l" + backgroundQuery), dark + "\(esc)]11;rgb:4545/6767/8989\(end)")
        XCTAssertEqual(exchange("\(esc)[?1049h"), light)
        terminal.resetConnectionState()
        XCTAssertEqual(recorder.reply, light, "Reset must not deliver the previous application's notification to the next connection")
        XCTAssertEqual(exchange(schemeQuery), dark)
        XCTAssertEqual(exchange("\(esc)[?1049h" + backgroundQuery), white)
    }

    func testPlainVimKeepsLightHighlightsLocallyAndOverSSH() async throws {
        let f = try TerminalFixture()
        addTeardownBlock { await f.cleanup() }
        let suite = "Docklark.VimColors." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let colors = TerminalColorSettings(defaults: defaults)
        f.session.terminal.colorSettings = colors
        f.session.terminal.temporaryPaletteID = "builtin.soft-dark"
        let file = f.directory.appendingPathComponent(".env")
        let sample = (1...120).map { "# comment \($0)\nSAMPLE_\($0)=1800\n" }.joined()
        try sample.write(to: file, atomically: true, encoding: .utf8)
        try await f.local()
        for remote in [false, true] {
            if remote {
                let port = try f.startServer()
                try await Task.sleep(for: .milliseconds(200))
                f.type(f.connectCommand(port: port))
                try await f.wait { f.session.state == .connected }
                try await f.waitForInteractiveShell()
            }
            // Use only the shipped Vim runtime. Leave color detection and syntax colors at their defaults.
            f.type("cd \(SessionBridge.shellQuote(f.directory.path))\r")
            f.type("export VIMINIT='set nocompatible runtimepath=$VIMRUNTIME packpath=$VIMRUNTIME viminfofile=NONE noswapfile | filetype on | syntax on'\r")
            for preferred in [false, true] {
                colors.prefersLightFullScreenColors = preferred
                f.type("vim .env\r")
                try await f.wait { f.output.contains("# comment 1") && f.session.terminal.withTerminal { $0.isCurrentBufferAlternate } }
                func snapshot(_ suffix: String) async throws -> [String] {
                    let name = "state-\(remote)-\(preferred)-\(suffix)"
                    let report = f.directory.appendingPathComponent(name)
                    f.type(":call wait(3000, {-> !empty(v:termrbgresp)})\r")
                    f.type(":call writefile([&bg, synIDattr(hlID('Comment'),'fg','cterm'), string(line('w0')), string(!empty(v:termrbgresp))], '\(name)')\r")
                    try await f.wait {
                        (try? String(contentsOf: report, encoding: .utf8))?.split(separator: "\n").count == 4
                    }
                    return try String(contentsOf: report, encoding: .utf8).split(separator: "\n").map(String.init)
                }
                let first = try await snapshot("open")
                f.type("\u{06}\u{06}")
                let scrolled = try await snapshot("scroll")
                for state in [first, scrolled] {
                    XCTAssertEqual(state.count, 4)
                    XCTAssertEqual(state.first, preferred ? "light" : "dark")
                    XCTAssertEqual(state.dropFirst().first, preferred ? "4" : "14")
                    XCTAssertEqual(state.last, "1", "Vim must have processed the actual terminal reply")
                }
                XCTAssertGreaterThan(Int(scrolled.dropFirst(2).first ?? "") ?? 0, 1)
                f.type(":q\r")
                try await f.wait { !f.session.terminal.withTerminal { $0.isCurrentBufferAlternate } }
            }
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), sample)
    }
}
