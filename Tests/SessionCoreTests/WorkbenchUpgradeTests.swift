import Foundation
import XCTest

@testable import SessionCore

final class WorkbenchUpgradeTests: XCTestCase {
    private func sample(uptime: String = "1234.5", rx: UInt64 = 1000, tx: UInt64 = 2000, index: String = "2") throws
        -> RemoteMetricsSample
    {
        var bytes = metricsFixture(uptime: uptime)
        bytes.append(
            Data(
                "\nDOCKLARK_EXT_V1\nnet\teth0\t\(rx)\t\(tx)\t\nindex\teth0\t\(index)\nroute\teth0\naddr\teth0\t192.0.2.1/24\ncore\tcpu0\t1\t0\t1\t10\t1\t0\t0\t0\ntemperature\t26.5\nblock\tsda\t1024\t2048\nDOCKLARK_EXT_END\n"
                    .utf8))
        return try RemoteMetricsSample.parse(bytes)
    }
    func testExtensionParsingPreservesBaseMetricsAndNetworkIdentity() throws {
        let value = try sample()
        XCTAssertEqual(value.memoryPercent, 60)
        XCTAssertEqual(value.networkInterfaces.count, 1)
        XCTAssertEqual(value.networkInterfaces.first?.identity, "2")
        XCTAssertEqual(value.networkInterfaces.first?.addresses, ["192.0.2.1/24"])
        XCTAssertEqual(value.defaultInterface, "eth0")
        XCTAssertEqual(value.temperatureCelsius, 26.5)
        XCTAssertEqual(value.blockDevices.first?.readBytes, 1024)
        XCTAssertEqual(value.perCoreTicks["cpu0"]?.count, 8)
    }
    func testRatesUseActualIntervalAndRejectResetReplacementOrFirstSample() throws {
        let a = try sample()
        let b = try sample(uptime: "1237", rx: 3500, tx: 7000)
        XCTAssertEqual(b.networkRates(since: a)["eth0"], NetworkRate(received: 1000, sent: 2000))
        XCTAssertTrue(a.networkRates(since: nil).isEmpty)
        XCTAssertTrue(try sample(uptime: "1237", rx: 1).networkRates(since: a).isEmpty)
        XCTAssertTrue(try sample(uptime: "1237", index: "3").networkRates(since: a).isEmpty)
        XCTAssertTrue(a.networkRates(since: a).isEmpty)
    }
    func testOptionalMalformedMetricsDoNotEraseCPUAndMemory() throws {
        var bytes = metricsFixture()
        bytes.append(
            Data(
                "\nDOCKLARK_EXT_V1\nnet\teth0\t-1\tNaN\t\nfs\tdisk\t18446744073709551615\t1\tNaN\t-\t/\nDOCKLARK_EXT_END\n"
                    .utf8))
        let value = try RemoteMetricsSample.parse(bytes)
        XCTAssertEqual(value.memoryPercent, 60)
        XCTAssertTrue(value.filesystems.isEmpty)
        XCTAssertTrue(value.networkInterfaces.isEmpty)
    }
    func testDiskMountSpacesInodesAndAuxiliaryFiltering() throws {
        var value = try sample()
        value.readFilesystemExtension(
            "DOCKLARK_EXT_V1\nfs\t/dev/sda1\t1000\t100\t90\t-\t/with space\ninode\t/with space\t91\nfs\toverlay\t2000\t1000\t50\t-\t/var/lib/docker/overlay\nDOCKLARK_EXT_END"
        )
        XCTAssertEqual(value.filesystems.first?.mount, "/with space")
        XCTAssertEqual(value.filesystems.first?.inodePercent, 91)
        XCTAssertFalse(try XCTUnwrap(value.filesystems.first).isAuxiliary)
        XCTAssertTrue(value.filesystems[1].isAuxiliary)
    }
    func testHistoryHasTimeAndPointBoundsAndExplicitGaps() {
        var history = MetricsHistory()
        let now = Date()
        for i in 0..<2000 {
            history.append(
                .init(date: now.addingTimeInterval(Double(i)), cpu: Double(i % 100), memory: 50, received: 0, sent: 0))
        }
        XCTAssertEqual(history.points.count, 900)
        history.append(.init(date: now.addingTimeInterval(2000), cpu: nil, memory: nil, received: nil, sent: nil))
        XCTAssertNil(history.points.last?.cpu)
        XCTAssertLessThanOrEqual(history.points.last!.date.timeIntervalSince(history.points.first!.date), 900)
    }
    func testFilesystemTypesFilterLegacyNoneDevicesButKeepRealDataMounts() throws {
        var value = try sample()
        value.readFilesystemExtension("""
        DOCKLARK_EXT_V1
        fs\tnone\t1000\t900\t10\t-\t/run/shm
        fs\tnone\t1000\t900\t10\t-\t/sys/fs/cgroup
        fs\t/dev/sdb1\t1000\t100\t90\t-\t/run/data disk
        fs\t/dev/disk3s1\t1000\t400\t60\t-\t/System/Volumes/Data
        fstype\t/run/shm\ttmpfs
        fstype\t/sys/fs/cgroup\tcgroup
        fstype\t/run/data disk\text4
        fstype\t/System/Volumes/Data\tapfs
        DOCKLARK_EXT_END
        """)
        XCTAssertEqual(value.filesystems.map(\.isAuxiliary), [true, true, false, false])
        XCTAssertEqual(value.filesystems.filter { !$0.isAuxiliary }.map(\.mount), ["/run/data disk", "/System/Volumes/Data"])
    }
    func testTemplateExpansionDoesNotReexpandUserValuesAndQuotesShellSyntax() throws {
        let value = "a'; $(printf injected) {{other}}"
        let result = try CommandTemplate.render(
            "printf %s {{value}} {{other}}", parameters: [], values: ["value": value, "other": "b"])
        XCTAssertEqual(result, "printf %s " + ShellArgument.quote(value) + " 'b'")
        XCTAssertEqual(CommandTemplate.names(in: "{{a}} {{a}} {{b}} {{bad-name}}"), ["a", "b"])
        XCTAssertThrowsError(try CommandTemplate.render("echo {{a}}", parameters: [], values: [:]))
        XCTAssertThrowsError(try CommandTemplate.render("echo '{{a}}'", parameters: [], values: ["a": "x"]))
        XCTAssertThrowsError(try CommandTemplate.render("cat <<EOF\n{{a}}\nEOF", parameters: [], values: ["a": "x"]))
        XCTAssertEqual(
            try CommandTemplate.render(
                "{{script}}", parameters: [.init(name: "script", raw: true)], values: ["script": "echo ok"]), "echo ok")
    }
    func testLegacyCommandsAndForwardRulesDecodeWithoutNewFields() throws {
        let command = try JSONDecoder().decode(
            QuickCommand.self,
            from: Data(
                "{\"id\":\"00000000-0000-0000-0000-000000000001\",\"name\":\"literal\",\"group\":\"默认\",\"text\":\"echo {{literal}}\",\"mode\":\"preview\",\"dangerous\":false}"
                    .utf8))
        XCTAssertNil(command.templateEnabled)
        XCTAssertNil(command.parameters)
        try command.validate()
        let forward = try JSONDecoder().decode(
            SSHPortForward.self,
            from: Data(
                "{\"kind\":\"local\",\"listenPort\":8080,\"destinationHost\":\"localhost\",\"destinationPort\":80}".utf8
            ))
        XCTAssertTrue(forward.startsAutomatically)
        XCTAssertEqual(forward.specification, "127.0.0.1:8080:localhost:80")
        XCTAssertEqual(forward.stableID, "local:8080:localhost:80")
    }
    func testDisabledAutoForwardIsExcludedFromLaunchButRetainedInProfile() throws {
        var options = ConnectionOptions()
        var forward = SSHPortForward(kind: .dynamic, listenPort: 8080)
        forward.startWithSession = false
        options.forwards = [forward]
        let config = try SSHLaunchConfiguration(host: "example.test", port: "22", username: "ops", options: options)
        XCTAssertFalse(config.arguments.contains("-D"))
        XCTAssertTrue(config.arguments.contains("ClearAllForwardings=yes"))
        XCTAssertEqual(options.forwards?.count, 1)
    }
    func testProcessParserAndTerminationBindToPIDStartIdentity() throws {
        let entries = try RemoteProcessEntry.parse(
            Data("321\t123456\tops\t25.0\t1024\tprogram --arg with spaces\n".utf8))
        let entry = try XCTUnwrap(entries.first)
        let command = try RemoteToolCommand.terminate(entry)
        XCTAssertEqual(entry.command, "program --arg with spaces")
        XCTAssertTrue(command.contains("123456"))
        XCTAssertTrue(command.contains("kill -TERM 321"))
        let one = try XCTUnwrap(RemoteProcessEntry.parse(Data("1\t10\troot\t0\t0\tinit".utf8)).first)
        XCTAssertThrowsError(try RemoteToolCommand.terminate(one))
    }
    func testContainerParsingDoesNotExposeEnvironmentAndValidatesFullID() throws {
        let id = String(repeating: "a", count: 64)
        let json =
            "[{\"Id\":\"\(id)\",\"Name\":\"/web\",\"Config\":{\"Image\":\"nginx\",\"Env\":[\"SECRET=value\"]},\"State\":{\"Status\":\"running\",\"Running\":true},\"NetworkSettings\":{\"Ports\":{\"80/tcp\":[{\"HostIp\":\"127.0.0.1\",\"HostPort\":\"8080\"}]}}}]"
        let container = try XCTUnwrap(RemoteContainer.parse(Data(json.utf8)).first)
        XCTAssertEqual(container.name, "web")
        XCTAssertEqual(container.ports, "127.0.0.1:8080 → 80/tcp")
        XCTAssertFalse(String(describing: container).contains("SECRET"))
        XCTAssertThrowsError(try RemoteToolCommand.container("a; echo bad", action: "stop"))
        XCTAssertThrowsError(try RemoteToolCommand.container(id, action: "prune"))
        XCTAssertTrue(try RemoteToolCommand.container(id, action: "logs").contains("--tail 200"))
    }
    func testJSONThemeImportsAsNewIDAndRejectsInvalidPalettes() throws {
        let source = TerminalPalette.builtIns[0]
        let imported = try TerminalPaletteImport.read(JSONEncoder().encode(source), name: "import", iterm: false)
        XCTAssertNotEqual(imported.id, source.id)
        XCTAssertFalse(imported.isBuiltIn)
        XCTAssertEqual(imported.ansi, source.ansi)
        XCTAssertThrowsError(
            try TerminalPaletteImport.read(Data(repeating: 0, count: 1024 * 1024 + 1), name: "large", iterm: false))
    }
    func testITermColorsImportAndRequiredChannelValidation() throws {
        var colors: [String: Any] = [:]
        for name in ["Foreground Color", "Background Color"] + (0..<16).map({ "Ansi \($0) Color" }) {
            colors[name] = ["Color Space": "sRGB", "Red Component": 0.25, "Green Component": 0.5, "Blue Component": 1.0]
        }
        let data = try PropertyListSerialization.data(fromPropertyList: colors, format: .xml, options: 0)
        let value = try TerminalPaletteImport.read(data, name: "sample", iterm: true)
        XCTAssertEqual(value.foreground, 0x4080FF)
        XCTAssertEqual(value.ansi.count, 16)
        colors["Foreground Color"] = ["Red Component": 2.0, "Green Component": 0.0, "Blue Component": 0.0]
        XCTAssertThrowsError(
            try TerminalPaletteImport.read(
                PropertyListSerialization.data(fromPropertyList: colors, format: .xml, options: 0), name: "bad",
                iterm: true))
    }
    func testGB18030AndBinaryTextAreLosslessOrReadOnly() throws {
        let text = "中文配置"
        let data = try XCTUnwrap(text.data(using: SFTPTextSnapshot.gb18030))
        let snap = SFTPTextSnapshot(
            path: .init("/test"), attributes: .init(size: UInt64(data.count), permissions: 0o100600), data: data,
            atomicSave: false)
        XCTAssertNil(snap.text(encoding: .utf8))
        XCTAssertEqual(snap.text(encoding: SFTPTextSnapshot.gb18030), text)
        let binary = SFTPTextSnapshot(
            path: .init("/test"), attributes: .init(), data: Data([0, 1, 2]), atomicSave: false)
        XCTAssertNil(binary.text(encoding: .utf8))
    }
    @MainActor
    func testNativeMacMetricsAndFilesystemsUseCurrentSystemFormats() async throws {
        #if os(macOS)
            let bytes: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
                _ = MonitorProcess(executable: "/bin/sh", arguments: ["-c", RemoteMetricsCommand.script], timeout: 15) {
                    continuation.resume(returning: $0)
                }
            }
            var sample = try RemoteMetricsSample.parse(bytes.get())
            XCTAssertEqual(sample.platform, .macOS)
            XCTAssertFalse(sample.networkInterfaces.isEmpty)
            let disks: Result<Data, ResourceMonitorError> = await withCheckedContinuation { continuation in
                _ = MonitorProcess(executable: "/bin/sh", arguments: ["-c", ExtendedMetricsCommand.filesystems]) {
                    continuation.resume(returning: $0)
                }
            }
            sample.readFilesystemExtension(String(decoding: try disks.get(), as: UTF8.self))
            XCTAssertTrue(sample.filesystems.contains { $0.mount == "/" })
            XCTAssertNotNil(sample.filesystems.first?.inodePercent)
            XCTAssertEqual(sample.filesystems.first(where: { $0.mount == "/" })?.fileSystemType, "apfs")
        #endif
    }
    func testOptInCapturedLinuxSamplesAndProcessList() throws {
        guard let directory = ProcessInfo.processInfo.environment["DOCKLARK_UPGRADE_CAPTURE_DIR"] else {
            throw XCTSkip("Opt in to validate private, read-only SSH captures")
        }
        let root = URL(fileURLWithPath: directory)
        let sample = try RemoteMetricsSample.parse(Data(contentsOf: root.appendingPathComponent("metrics")))
        XCTAssertEqual(sample.platform, .linux)
        XCTAssertFalse(sample.networkInterfaces.isEmpty)
        XCTAssertNotNil(sample.defaultInterface)
        XCTAssertFalse(sample.perCoreTicks.isEmpty)
        let processes = try RemoteProcessEntry.parse(Data(contentsOf: root.appendingPathComponent("processes")))
        XCTAssertFalse(processes.isEmpty)
        _ = try RemoteContainer.parse(Data(contentsOf: root.appendingPathComponent("containers")))
        var withDisks = sample
        withDisks.readFilesystemExtension(
            try String(contentsOf: root.appendingPathComponent("filesystems"), encoding: .utf8))
        XCTAssertTrue(withDisks.filesystems.contains { $0.mount == "/" })
    }
    @MainActor
    func testPausePreservesHistoryAndResumeRequiresFreshBaseline() throws {
        var callbacks: [ResourceMonitor.Completion] = []
        let monitor = ResourceMonitor(schedulesAutomatically: false) { _, done in
            callbacks.append(done)
            return {}
        }
        let target = try RemoteMonitorTarget(
            generation: UUID(), socketPath: "/tmp/docklark-test/m-1", host: "example.test", port: 22, username: "ops")
        monitor.configure(target: target, interval: 5, enabled: true, idleReason: "")
        monitor.refreshNow()
        callbacks[0](.success(metricsFixture()))
        monitor.configure(target: target, interval: 5, enabled: false, idleReason: "")
        XCTAssertNotNil(monitor.presentation.sample)
        XCTAssertTrue(monitor.presentation.isStale)
        XCTAssertFalse(monitor.presentation.history.points.isEmpty)
        monitor.configure(target: target, interval: 5, enabled: true, idleReason: "")
        monitor.refreshNow()
        callbacks[1](.success(metricsFixture(uptime: "1239.5")))
        XCTAssertNil(monitor.presentation.cpuPercent)
    }
}
