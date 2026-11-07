import Foundation
import XCTest
@testable import SessionCore

final class AIQueryExperienceTests: XCTestCase {
    func testReadOnlyQueriesRejectShellExecutionAndMutationEscapes() throws {
        for command in ["pwd", "uname -a", "df -h", "free -m", "ss -lntup", "ip addr show", "systemctl --user list-units --state=running", "systemctl status ssh.service", "ps -eo pid,user,pcpu,pmem,rss,comm"] {
            XCTAssertFalse(try AIReadOnlyCommand.command(command, directory: "/tmp/中文 ' dir").isEmpty, command)
        }
        for command in ["systemctl restart ssh", "systemctl status ssh --host=other", "systemctl status ssh --root=/tmp", "ss -F /etc/shadow", "ps aux", "cat .ssh/id_rsa", "sh -c 'uname'", "uname; id", "uname | sh", "pwd > /tmp/file", "uname $(id)", "env", "find . -exec sh x", "awk 'BEGIN { system(\"id\") }'", "systemctl status '$(id)'", "uname\nid", "df `id`"] {
            XCTAssertThrowsError(try AIReadOnlyCommand.command(command, directory: "/tmp"), command)
        }
        XCTAssertThrowsError(try AIReadOnlyCommand.command("pwd", directory: ""))
        XCTAssertTrue(try AIReadOnlyCommand.command("systemctl status ssh", directory: "/tmp").contains("'--no-pager'"))
    }
    func testTerminalContextRejectsNestedForegroundAndInvalidPaths() throws {
        let context = AITerminalContext(directory: "/tmp/中文 ' space", hostname: "host", username: "demo", process: "bash", pid: 99, tty: 34819)
        XCTAssertEqual(try AITerminalContext.decode(JSONEncoder().encode(context)), context)
        for invalid in [AITerminalContext(directory: "/tmp", hostname: "h", username: "u", process: "ssh", pid: 9, tty: 1),
                        AITerminalContext(directory: "relative", hostname: "h", username: "u", process: "bash", pid: 9, tty: 1),
                        AITerminalContext(directory: "/tmp", hostname: "h", username: "u", process: "bash", pid: 9, tty: 0)] {
            XCTAssertThrowsError(try AITerminalContext.decode(JSONEncoder().encode(invalid)))
        }
    }
    func testForegroundContextUsesRealReceiptAndPinsShellIdentity() throws {
        func receipt(_ text: String, exit: Int = 0, truncated: Bool = false) -> AITerminalResult { .init(output: text, exitCode: exit, truncated: truncated) }
        let output = "/srv/中文 project\ntarget-host\nroot\n/bin/-bash\n123\n/dev/pts/3\n"
        let context = try AITerminalContext.decodeForeground(receipt(output))
        XCTAssertEqual(context.directory, "/srv/中文 project"); XCTAssertEqual(context.process, "bash")
        XCTAssertEqual(context.hostname, "target-host"); XCTAssertEqual(context.source, "foreground-terminal")
        XCTAssertTrue(context.isSameShell(as: try AITerminalContext.decodeForeground(receipt(output.replacingOccurrences(of: "/srv/中文 project", with: "/tmp")))))
        XCTAssertEqual(context.terminalDevice, "/dev/pts/3")
        for changed in [output.replacingOccurrences(of: "target-host", with: "other-host"), output.replacingOccurrences(of: "root", with: "other-user"), output.replacingOccurrences(of: "123", with: "456"), output.replacingOccurrences(of: "/dev/pts/3", with: "/dev/pts/4")] {
            XCTAssertFalse(context.isSameShell(as: try AITerminalContext.decodeForeground(receipt(changed))))
        }
        for invalid in [receipt(output, exit: 7), receipt(output, truncated: true), receipt("Opt> "), receipt(output.replacingOccurrences(of: "/bin/-bash", with: "ssh")), receipt(output.replacingOccurrences(of: "/dev/pts/3", with: "?")), receipt(output + "unexpected\n")] {
            XCTAssertThrowsError(try AITerminalContext.decodeForeground(invalid))
        }
        XCTAssertFalse(AITerminalContext.foregroundCommand.contains("\n"), "保持交互 Shell 的 PID，不能启动新的 sh -c 探测进程")
        XCTAssertFalse(AITerminalContext.foregroundCommand.contains("stat "), "避免依赖不同 GNU/BSD stat 版本的格式字段")
    }
    func testMarkdownTablesPreserveEscapedPipesAndExportCompleteCSV() throws {
        let sections = AIMarkdownSection.parse("查询结果：\n\n| 项目 | 状态 |\n| :--- | ---: |\n| SSH | running |\n| a\\|b | `x|y` |\n\n后续建议")
        let table = try XCTUnwrap(sections.compactMap { if case .table(let value) = $0 { return value }; return nil }.first)
        XCTAssertEqual(table.headers, ["项目", "状态"])
        XCTAssertEqual(table.rows, [["SSH", "running"], ["a|b", "`x|y`"]])
        XCTAssertTrue(table.csv.contains("\"a|b\",\"`x|y`\"\r\n"))
        XCTAssertEqual(sections.last, .text("\n后续建议"))
        XCTAssertEqual(AIMarkdownSection.parse("a | b\nnot a divider"), [.text("a | b\nnot a divider")])
        let export = AIMarkdownTable(headers: ["值", "备注"], rows: [["=1+2", "a\"b"], ["-3", "@SUM(A1)"]])
        XCTAssertTrue(export.csv.contains("\"'=1+2\",\"a\"\"b\"")); XCTAssertTrue(export.csv.contains("\"-3\",\"'@SUM(A1)\""))
    }
    func testMarkdownExportIncludesAllRowsAndEscapesDelimiters() throws {
        let table = AIMarkdownTable(headers: ["项目", "值"], rows: (0..<140).map { [String($0), $0 == 0 ? "a|b\\c" : "正常"] })
        XCTAssertTrue(table.markdown.contains("| --- | --- |")); XCTAssertTrue(table.markdown.contains("a\\|b\\\\c"))
        let sections = AIMarkdownSection.parse(table.markdown)
        guard case .table(let restored) = sections.first else { return XCTFail("Export must remain a Markdown table") }
        XCTAssertEqual(restored, table)
        for preset in AIProviderPreset.all where preset.id != "custom" { XCTAssertNotNil(AIProviderPreset.iconData(preset.id, dark: true)); XCTAssertNotNil(AIProviderPreset.iconData(preset.id, dark: false)) }
    }
    func testServicesPortsAndNetworkHaveReadOnlyToolsOnLegacyHosts() throws {
        for name in ["get_services", "get_listening_ports", "get_network"] {
            let command = try AIToolPolicy.command(for: .init(id: "c", name: name, arguments: "{}"), root: "")
            XCTAssertFalse(command.isEmpty)
            XCTAssertFalse(command.contains("apt-get")); XCTAssertFalse(command.contains("restart"))
        }
        XCTAssertTrue(try AIToolPolicy.command(for: .init(id: "c", name: "get_services", arguments: "{}"), root: "").contains("initctl list"))
    }
    func testProcessQueryReturnsPIDUserCPUResidentMemoryAndName() throws {
        let command = try AIToolPolicy.command(for: .init(id: "c", name: "get_processes", arguments: "{}"), root: "")
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", command]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run(); let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let rows = String(decoding: data, as: UTF8.self).split(separator: "\n")
        XCTAssertFalse(rows.isEmpty); XCTAssertLessThanOrEqual(rows.count, 50)
        for row in rows {
            let fields = row.split(whereSeparator: { $0.isWhitespace })
            XCTAssertGreaterThanOrEqual(fields.count, 5)
            guard fields.count >= 5 else { continue }
            XCTAssertNotNil(Int(fields[0])); XCTAssertNotNil(Double(fields[2])); XCTAssertNotNil(Int(fields[3]))
        }
    }
}
