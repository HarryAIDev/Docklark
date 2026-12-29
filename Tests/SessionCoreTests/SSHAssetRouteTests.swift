import Foundation
import XCTest
@testable import SessionCore

final class SSHAssetRouteTests: XCTestCase {
    func testOnlyConfirmedMuxSessionsAllowPrivateChannelCleanup() {
        let header = "The following connections are open:\n"
        let primary = "  #1 client-session (t4 [session] r0 nm0 i0/0 o0/0 e[write]/0 fd 5/6/7 sock -1 cc -1 nc0 io 0x01/0x00 RTI)\n"
        let control = "  #2 mux-control (t16 [mux-control] nr0 m0 i0/0 o0/0 e[closed]/0 fd 8/8/-1 sock 8 cc -1 c3 io 0x01/0x00 I)\n"
        let monitor = "  #3 client-session (t4 [session] r1 nm0 i0/0 o0/0 e[write]/0 fd 9/10/11 sock -1 cc 2 nc0 io 0x01/0x00 RTI)\n"
        XCTAssertTrue(InteractiveAssetChannel.onlyMultiplexedSessions(Data((header + control + monitor).utf8)))
        for report in ["", header + control, monitor, header + primary + control + monitor,
                       header + monitor + primary, header + monitor + "  #4 client-session (unknown)\n",
                       header + monitor.replacingOccurrences(of: "cc 2", with: "cc ?")] {
            XCTAssertFalse(InteractiveAssetChannel.onlyMultiplexedSessions(Data(report.utf8)))
        }
    }

    func testFragmentedAssetEventAndReturnToMenuReplaceContext() {
        var route = TerminalTargetRoute()
        let bytes = Array("\u{1b}]2;ssh://root@192.0.2.242\u{7}".utf8)
        for byte in bytes { route.consume(Data([byte])) }
        XCTAssertEqual(route.asset?.host, "192.0.2.242")
        let revision = route.revision
        route.consume(Data("root@another-host:~# ".utf8))
        XCTAssertEqual(route.revision, revision, "Prompt text must never change identity")
        route.consume(Data("\r\nOpt> ".utf8))
        XCTAssertNil(route.asset); XCTAssertTrue(route.isMenu)
        XCTAssertGreaterThan(route.revision, revision)
    }
    func testInvalidAnnouncementsCannotSupplyCredentialsOrShellSyntax() {
        for title in ["root@host", "ssh://root:password@192.0.2.242", "ssh://root@host/path", "ssh://root@host?x=1", "ssh://root@bad%20host", "ssh://$(id)@host"] {
            XCTAssertNil(SSHAssetEndpoint(title: title))
        }
    }
    func testSearchAndAccountMenusClearThePreviousAssetAndPasswordInputIsNotARoute() {
        for menu in ["Opt> ", "[Host]>", "[Account]> ", "[Asset]> "] {
            var route = TerminalTargetRoute()
            route.consume(Data("\u{1b}]2;ssh://root@192.0.2.242\u{7}".utf8))
            route.consume(Data(("logout\r\n" + menu).utf8))
            XCTAssertNil(route.asset); XCTAssertTrue(route.isMenu, menu)
        }
        var route = TerminalTargetRoute()
        route.consume(Data("\r\n[sudo] password for root: ".utf8))
        route.submitted("ssh root@192.0.2.1") // sensitive input must never become SSH arguments
        XCTAssertTrue(route.nestedHops.isEmpty); XCTAssertFalse(route.blocked)
    }
    func testNestedSSHStopsParentCollectionUntilNewAssetAnnouncement() {
        var route = TerminalTargetRoute()
        route.consume(Data("\u{1b}]2;ssh://root@192.0.2.242\u{7}".utf8))
        route.submitted("ssh -p 2200 user@127.0.0.1")
        XCTAssertTrue(route.blocked)
        route.consume(Data("user@device:~$ ".utf8)); XCTAssertFalse(route.blocked)
        XCTAssertEqual(route.nestedHops.last?.host, "127.0.0.1")
        route.consume(Data("\u{1b}]2;ssh://root@192.0.2.243\u{7}".utf8))
        XCTAssertFalse(route.blocked); XCTAssertEqual(route.asset?.host, "192.0.2.243")
    }
    func testBootstrapDoesNotSendACommandUntilExactAssetIsSelected() throws {
        var bootstrap = SSHAssetBootstrap(asset: try XCTUnwrap(SSHAssetEndpoint(title: "ssh://root@192.0.2.242")))
        XCTAssertNil(try bootstrap.consume(Data("root@print-test:~# ".utf8)))
        XCTAssertEqual(try bootstrap.consume(Data("Opt> ".utf8)), "192.0.2.242\r")
        XCTAssertThrowsError(try bootstrap.consume(Data("\u{1b}]2;ssh://root@192.0.2.243\u{7}".utf8)))
        XCTAssertNil(bootstrap.identity)
    }
    func testBootstrapRequiresRealCommandReceiptAndMatchingAddressAndUser() throws {
        for (user, address, shouldPass) in [("root", "192.0.2.242 192.0.2.150", true), ("root", "192.0.2.24", false), ("other", "192.0.2.242", false)] {
            var bootstrap = SSHAssetBootstrap(asset: try XCTUnwrap(SSHAssetEndpoint(title: "ssh://root@192.0.2.242")))
            _ = try bootstrap.consume(Data("Opt> ".utf8))
            let command = try XCTUnwrap(bootstrap.consume(Data("\u{1b}]2;ssh://root@192.0.2.242\u{7}".utf8)))
            _ = try bootstrap.consume(Data(command.utf8)) // echoed source is not a receipt
            XCTAssertNil(bootstrap.identity)
            let nonce = try XCTUnwrap(command.range(of: "DocklarkAI="))
            let token = command[nonce.upperBound...].prefix(while: { $0 != ":" })
            let response = "\u{1b}]1337;DocklarkAI=\(token):BEGIN\u{7}print-test\r\n\(user)\r\n\(address)\r\nboot-id\r\n\u{1b}]1337;DocklarkAI=\(token):END:0\u{7}"
            if shouldPass {
                _ = try bootstrap.consume(Data(response.utf8)); XCTAssertEqual(bootstrap.identity?.first, "print-test")
            } else { XCTAssertThrowsError(try bootstrap.consume(Data(response.utf8))); XCTAssertNil(bootstrap.identity) }
        }
    }
    func testInvalidToolResponsesAreFailuresAndOnlyValidEmptyContainersAreEmpty() throws {
        for value in ["", "Welcome to JumpServer", "123\tbad"] {
            XCTAssertThrowsError(try RemoteProcessEntry.parse(Data(value.utf8)))
            XCTAssertThrowsError(try RemoteContainer.parse(Data(value.utf8)))
        }
        XCTAssertEqual(try RemoteContainer.parse(Data("[]".utf8)), [])
        XCTAssertThrowsError(try RemoteContainerStatistic.parse(Data("invalid".utf8)))
        let statistics = try RemoteContainerStatistic.parse(Data(#"{"ID":"aaaaaaaaaaaa","CPUPerc":"1.0%","MemUsage":"10MiB / 1GiB","PIDs":3}"#.utf8))
        XCTAssertEqual(statistics.first?.cpu, "1.0%", "Unrelated numeric fields must not discard valid metrics")
    }
    func testNestedRouteAndExitAreBoundToExplicitSSHAndTransportClose() throws {
        var route = TerminalTargetRoute()
        route.submitted("ssh -p 2222 ops@198.51.100.8")
        XCTAssertTrue(route.blocked)
        route.consume(Data("Last login: now\r\nops@worker:~$ ".utf8))
        XCTAssertFalse(route.blocked); XCTAssertEqual(route.nestedHops.last?.port, 2222)
        route.submitted("exit"); XCTAssertTrue(route.blocked)
        route.consume(Data("logout\r\nConnection to 198.51.100.8 closed.\r\nroot@parent:~# ".utf8))
        XCTAssertFalse(route.blocked); XCTAssertTrue(route.nestedHops.isEmpty)
        for command in ["ssh host; reboot", "ssh $(hostname)", "ssh -o ProxyCommand=bad host", "ssh host remote-command", "ssh root:password@host"] {
            XCTAssertNil(NestedSSHHop(command: command))
        }
        let hop = try XCTUnwrap(NestedSSHHop(command: "ssh -o 'StrictHostKeyChecking no' -p 2222 root@198.51.100.8"))
        let wrapped = hop.wrap("hostname")
        XCTAssertTrue(wrapped.contains("StrictHostKeyChecking=yes")); XCTAssertTrue(wrapped.contains("BatchMode=yes"))
        XCTAssertFalse(wrapped.contains("Checking no"))
    }
}

@MainActor
final class SSHAssetLiveTests: XCTestCase {
    func testExistingAuthenticatedBastionChannelCollectsActualAsset() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let socket = environment["DOCKLARK_ASSET_LIVE_SOCKET"], let url = environment["DOCKLARK_ASSET_LIVE_URL"],
              let entry = environment["DOCKLARK_ASSET_LIVE_ENTRY"], let user = environment["DOCKLARK_ASSET_LIVE_USER"],
              let port = Int(environment["DOCKLARK_ASSET_LIVE_PORT"] ?? "") else { throw XCTSkip("Opt-in existing authenticated bastion connection") }
        var target = try RemoteMonitorTarget(generation: UUID(), socketPath: socket, host: entry, port: port, username: user)
        target.interactiveAsset = try XCTUnwrap(SSHAssetEndpoint(title: url))
        defer { InteractiveAssetChannel.invalidate(target.generation) }
        func query(_ command: String, limit: Int = 2 * 1024 * 1024) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                _ = RemoteToolExecutor.run(target: target, command: command, timeout: 20, maximumBytes: limit) { continuation.resume(with: $0) }
            }
        }
        let metrics = try RemoteMetricsSample.parse(await query(RemoteMetricsCommand.script))
        XCTAssertEqual(metrics.hostname, environment["DOCKLARK_ASSET_LIVE_HOSTNAME"])
        XCTAssertGreaterThan(metrics.memoryTotalKiB, 0); XCTAssertFalse(metrics.networkInterfaces.isEmpty)
        let processes = try RemoteProcessEntry.parse(await query(RemoteToolCommand.processes))
        XCTAssertFalse(processes.isEmpty)
        let containers = try RemoteContainer.parse(await query(RemoteToolCommand.containers))
        XCTAssertFalse(containers.isEmpty)
        let states = try await query("docker inspect --format '{{.Id}} {{.State.Status}}' " + containers.map(\.id).joined(separator: " "))
        let actualStates = Dictionary(uniqueKeysWithValues: String(decoding: states, as: UTF8.self).split(separator: "\n").compactMap { line -> (String, String)? in
            let parts = line.split(separator: " "); return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
        })
        for container in containers { XCTAssertEqual(container.state, actualStates[container.id], container.name) }
        let stats = try await query(RemoteToolCommand.containerStats)
        XCTAssertFalse(try RemoteContainerStatistic.parse(stats).isEmpty)
        let statLine = try XCTUnwrap(String(decoding: stats, as: UTF8.self).split(separator: "\n").first)
        let statRecord = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statLine.utf8)) as? [String: Any])
        print("BASTION_STATS_FIELDS=" + statRecord.keys.sorted().joined(separator: ","))
        print("BASTION_STATS_TYPES=" + statRecord.keys.sorted().map { $0 + ":" + String(describing: type(of: statRecord[$0]!)) }.joined(separator: ","))
        let statID = statRecord["ID"] as? String ?? ""
        XCTAssertTrue(!statID.isEmpty && containers.contains(where: { $0.id.hasPrefix(statID) }))
        let logs = try await query(RemoteToolCommand.container(try XCTUnwrap(containers.first).id, action: "logs"))
        XCTAssertFalse(logs.isEmpty)
        print("BASTION_ASSET_OK host=\(metrics.hostname) processes=\(processes.count) containers=\(containers.count) statBytes=\(stats.count) logBytes=\(logs.count)")
        if let command = environment["DOCKLARK_ASSET_LIVE_NESTED"] {
            InteractiveAssetChannel.invalidate(target.generation)
            let asset = target.interactiveAsset
            target = try RemoteMonitorTarget(generation: UUID(), socketPath: socket, host: entry, port: port, username: user)
            target.interactiveAsset = asset; target.nestedHops = [try XCTUnwrap(NestedSSHHop(command: command))]
            let nested = try RemoteMetricsSample.parse(await query(RemoteMetricsCommand.script))
            XCTAssertEqual(nested.hostname, metrics.hostname)
            let nestedProcesses = try RemoteProcessEntry.parse(await query(RemoteToolCommand.processes))
            XCTAssertFalse(nestedProcesses.isEmpty)
            print("BASTION_NESTED_SSH_OK host=\(nested.hostname) processes=\(nestedProcesses.count)")
        }
    }
}
