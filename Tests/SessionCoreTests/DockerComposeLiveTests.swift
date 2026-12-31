import Foundation
import XCTest
@testable import SessionCore

@MainActor
final class DockerComposeLiveTests: XCTestCase {
    private func settings() throws -> [String: String] {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_PHASE2_LIVE"] == "1", "Explicit live Compose acceptance")
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(ProcessInfo.processInfo.environment["DOCKLARK_PHASE2_FIXTURE"]))))
    }
    private func target(_ socket: String, host: String, username: String) throws -> RemoteMonitorTarget {
        let stem = URL(fileURLWithPath: socket).deletingLastPathComponent().lastPathComponent.replacingOccurrences(of: "docklark-", with: "")
        let formatted = [stem.prefix(8), stem.dropFirst(8).prefix(4), stem.dropFirst(12).prefix(4), stem.dropFirst(16).prefix(4), stem.dropFirst(20)].map(String.init).joined(separator: "-")
        return try RemoteMonitorTarget(generation: XCTUnwrap(UUID(uuidString: formatted)), socketPath: socket, host: host, port: 22, username: username)
    }
    private func run(_ command: String, target: RemoteMonitorTarget, output: ((Data) -> Void)? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            RemoteToolExecutor.run(target: target, command: command, timeout: 120, maximumBytes: 4 * 1024 * 1024, onOutput: output) { continuation.resume(with: $0.mapError { $0 as Error }) }
        }
    }
    func testIsolatedProjectPullUpLogsServiceActionsAndDown() async throws {
        let values = try settings()
        let target = try target(XCTUnwrap(values["targetSocket"]),
                                host: XCTUnwrap(values["targetHost"]),
                                username: XCTUnwrap(values["targetUsername"]))
        let project = ComposeProject(name: try XCTUnwrap(values["project"]), directory: try XCTUnwrap(values["root"]) + "/project", files: [try XCTUnwrap(values["root"]) + "/project/compose.yml"])
        let initial = try ComposeInventory.parse(await run(DockerComposeCommand.inventory, target: target))
        XCTAssertTrue(initial.daemonAvailable)
        let cli = initial.cli
        func execute(_ action: ComposeAction, service: String? = nil) async throws -> Data {
            let result = try await run(DockerComposeCommand.run(action, project: project, cli: cli, service: service), target: target)
            print("LIVE_COMPOSE_ACTION_OK \(action.rawValue) scope=\(service ?? "project") bytes=\(result.count)")
            return result
        }
        func services() async throws -> [ComposeService] {
            let inventory = try ComposeInventory.parse(await run(DockerComposeCommand.inventory, target: target))
            return inventory.services.filter { $0.project == inventory.actualProjectName(project.name) }
        }
        do {
            var chunks = 0
            _ = try await run(DockerComposeCommand.run(.pull, project: project, cli: cli), target: target) { _ in chunks += 1 }
            XCTAssertGreaterThan(chunks, 0)
            print("LIVE_COMPOSE_PULL_OK streamed_chunks=\(chunks)")
            _ = try await execute(.validate)
            _ = try await execute(.up)
            let started = try await services()
            XCTAssertEqual(started.count, 2); XCTAssertTrue(started.allSatisfy { $0.state == "running" })
            let logs = String(decoding: try await execute(.logs), as: UTF8.self)
            XCTAssertTrue(logs.contains("PHASE2_SERVICE_READY")); XCTAssertTrue(logs.contains("PHASE2_WORKER_READY"))
            _ = try await execute(.stop, service: "worker")
            let stopped = try await services()
            XCTAssertEqual(stopped.first { $0.name == "worker" }?.state, "exited")
            XCTAssertEqual(stopped.first { $0.name == "app" }?.state, "running")
            _ = try await execute(.start, service: "worker")
            _ = try await execute(.restart, service: "app")
            let restarted = try await services()
            XCTAssertTrue(restarted.allSatisfy { $0.state == "running" })
            _ = try await execute(.status)
            _ = try await execute(.down)
            let removed = try await services()
            XCTAssertTrue(removed.isEmpty)
        } catch {
            _ = try? await execute(.down)
            throw error
        }
    }
}
