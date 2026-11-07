import Foundation
import XCTest
import SessionCore
@testable import Docklark

/// Requires an explicitly identified, already authenticated control master. Never authenticates or creates remote files.
@MainActor
final class AIRemoteAcceptanceTests: XCTestCase {
    func testReadOnlyToolsOnAuthenticatedLinuxHost() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["DOCKLARK_LIVE_SSH"] == "1", "Opt-in real SSH tool acceptance")
        let generation = try XCTUnwrap(environment["DOCKLARK_LIVE_SSH_GENERATION"].flatMap(UUID.init(uuidString:)))
        let target = try RemoteMonitorTarget(generation: generation,
            socketPath: XCTUnwrap(environment["DOCKLARK_LIVE_SSH_SOCKET"]), host: XCTUnwrap(environment["DOCKLARK_LIVE_SSH_HOST"]),
            port: 22, username: XCTUnwrap(environment["DOCKLARK_LIVE_SSH_USER"]))
        let calls: [AIToolCall] = [
            .init(id: "1", name: "get_environment", arguments: "{}"),
            .init(id: "2", name: "get_disk_usage", arguments: "{}"),
            .init(id: "3", name: "get_resources", arguments: "{}"),
            .init(id: "4", name: "get_processes", arguments: "{}"),
            .init(id: "5", name: "get_containers", arguments: "{}"),
            .init(id: "6", name: "list_directory", arguments: #"{"path":"."}"#),
            .init(id: "7", name: "read_text", arguments: #"{"path":"lsb-release"}"#),
            .init(id: "8", name: "read_log", arguments: #"{"path":"lsb-release"}"#)
        ]
        for call in calls {
            let command = try AIToolPolicy.command(for: call, root: "/etc")
            let data: Data = try await withCheckedThrowingContinuation { continuation in
                RemoteToolExecutor.run(target: target, command: command, timeout: 10, maximumBytes: 65536) { continuation.resume(with: $0.mapError { $0 as Error }) }
            }
            XCTAssertFalse(data.isEmpty, call.name)
            let text = AIToolPolicy.boundedOutput(String(decoding: data, as: UTF8.self))
            XCTAssertLessThanOrEqual(text.utf8.count, 32768)
            if call.name == "get_resources" { XCTAssertEqual(try RemoteMetricsSample.parse(data).platform, .linux) }
            if call.name == "read_text" || call.name == "read_log" { XCTAssertTrue(text.contains("DISTRIB_ID=Ubuntu")) }
            print("LIVE_SSH_TOOL_OK \(call.name) bytes=\(data.count)")
        }
    }
}

extension AIRemoteAcceptanceTests {
    func testForegroundDirectoryAndAutomaticServiceQueriesOnAuthenticatedHost() async throws {
        let values = ProcessInfo.processInfo.environment
        try XCTSkipUnless(values["DOCKLARK_LIVE_SSH"] == "1", "Opt-in current-terminal directory and real query acceptance")
        let target = try RemoteMonitorTarget(generation: XCTUnwrap(values["DOCKLARK_LIVE_SSH_GENERATION"].flatMap(UUID.init(uuidString:))), socketPath: XCTUnwrap(values["DOCKLARK_LIVE_SSH_SOCKET"]), host: XCTUnwrap(values["DOCKLARK_LIVE_SSH_HOST"]), port: 22, username: XCTUnwrap(values["DOCKLARK_LIVE_SSH_USER"]))
        func run(_ command: String) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                RemoteToolExecutor.run(target: target, command: command, timeout: 10, maximumBytes: 65536) { continuation.resume(with: $0.mapError { $0 as Error }) }
            }
        }
        let context = try AITerminalContext.decode(await run(AITerminalContext.command))
        XCTAssertTrue(context.directory.hasPrefix("/")); XCTAssertGreaterThan(context.tty, 0)
        for name in ["get_services", "get_listening_ports", "get_network", "run_readonly_command"] {
            let arguments = name == "run_readonly_command" ? #"{"command":"pwd"}"# : "{}"
            let output = try await run(AIToolPolicy.command(for: .init(id: "real", name: name, arguments: arguments), root: context.directory))
            XCTAssertFalse(output.isEmpty)
            if name == "run_readonly_command" { XCTAssertEqual(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), context.directory) }
            print("LIVE_AI_QUERY_OK \(name) bytes=\(output.count)")
        }
        print("LIVE_AI_TERMINAL_DIRECTORY_OK host=\(target.host) process=\(context.process)")
    }
}
