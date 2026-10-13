import Foundation
import XCTest
@testable import SessionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class SSHControlPathTests: XCTestCase {
    private let sessionID = UUID(uuidString: "B0C57C92-9D9E-47CB-8B07-0A46C87F988D")!
    private let generation = UUID(uuidString: "06A0EB1E-F1C9-4386-A796-0AFB83BA5BB6")!
    private let temporarySuffix = ".0123456789abcdef"

    private func socketPath(directory: URL? = nil, generation: UUID? = nil) -> String {
        let directory = directory ?? SSHControlPath.sessionDirectory(id: sessionID)
        return directory.appendingPathComponent("m-\((generation ?? self.generation).uuidString)").path
    }

    func testOriginalTwoUUIDPathExceedsDarwinLimitAfterOpenSSHSuffix() {
        let oldDirectory = URL(fileURLWithPath: "/tmp/docklark-\(sessionID.uuidString)", isDirectory: true)
        let old = socketPath(directory: oldDirectory)
        XCTAssertEqual(old.utf8.count, 89)
        XCTAssertEqual((old + temporarySuffix).utf8.count, 106)
        XCTAssertGreaterThanOrEqual((old + temporarySuffix).utf8.count, 104)
        XCTAssertFalse(SSHControlPath.isSafeForMultiplexing(old))
    }

    func testCompactDirectoryPreservesEveryUUIDDigit() {
        let directory = SSHControlPath.sessionDirectory(id: sessionID)
        XCTAssertEqual(directory.path, "/tmp/docklark-B0C57C929D9E47CB8B070A46C87F988D")
        XCTAssertEqual(directory.path.utf8.count, 46)
        let lastDigitChanged = UUID(uuidString: "B0C57C92-9D9E-47CB-8B07-0A46C87F988E")!
        XCTAssertNotEqual(directory, SSHControlPath.sessionDirectory(id: lastDigitChanged))
    }

    func testProductionShapeFitsIncludingSuffixAndNullTerminator() {
        let path = socketPath()
        XCTAssertEqual(path.utf8.count, 85)
        XCTAssertEqual((path + temporarySuffix).utf8.count, 102)
        XCTAssertLessThanOrEqual((path + temporarySuffix).utf8CString.count, 104)
        XCTAssertTrue(SSHControlPath.isSafeForMultiplexing(path))
    }

    func testExactDarwinBoundaryReservesSeventeenBytesAndTerminator() {
        let prefix = "/tmp/docklark-test/"
        func path(_ length: Int) -> String {
            prefix + String(repeating: "a", count: length - prefix.utf8.count)
        }
        XCTAssertEqual(SSHControlPath.maximumPathBytes, 86)
        XCTAssertTrue(SSHControlPath.isSafeForMultiplexing(path(86)))
        XCTAssertEqual((path(86) + temporarySuffix).utf8CString.count, 104)
        XCTAssertFalse(SSHControlPath.isSafeForMultiplexing(path(87)))
    }

    func testUnsafePathsAreRejectedByMasterAndMonitor() {
        let unsafe = ["", "/tmp/docklark-", "/tmp/docklark-/m", "/tmp/docklark-test/",
            "/tmp/docklark-test", "/tmp/docklark-test//m", "/tmp/docklark-test/sub/m",
            "/tmp/docklark-test/../m", "/tmp/docklark-test/%C", "/tmp/docklark-test/${HOME}",
            "/tmp/docklark-test/a b", "/tmp/docklark-test/a\nb", "/tmp/docklark-test/a\0b",
            "/tmp/docklark-test/中文", "/private/tmp/docklark-test/m", "/tmp/not-docklark/m",
            "/tmp/docklark-" + String(repeating: "a", count: 100) + "/m"]
        for path in unsafe {
            XCTAssertFalse(SSHControlPath.isSafeForMultiplexing(path), path.debugDescription)
            XCTAssertEqual(RemoteMetricsCommand.masterOptions(socketPath: path),
                ["-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no"])
            XCTAssertThrowsError(try target(path)) {
                XCTAssertEqual($0 as? ResourceMonitorError, .invalidTarget)
            }
        }
    }

    func testReconnectGetsDifferentSocketWithoutChangingDirectory() {
        let old = socketPath()
        let next = socketPath(generation: UUID())
        XCTAssertNotEqual(old, next)
        XCTAssertEqual(URL(fileURLWithPath: old).deletingLastPathComponent(),
                       URL(fileURLWithPath: next).deletingLastPathComponent())
        XCTAssertTrue(SSHControlPath.isSafeForMultiplexing(next))
    }

    func testTabsRemainIsolatedEvenWithSameGeneration() {
        XCTAssertNotEqual(socketPath(), socketPath(directory: SSHControlPath.sessionDirectory()))
    }

    func testManyFreshSessionDirectoriesRemainBoundedAndDistinct() {
        let paths = (0..<1000).map { _ in socketPath(directory: SSHControlPath.sessionDirectory()) }
        XCTAssertEqual(Set(paths).count, 1000)
        XCTAssertTrue(paths.allSatisfy { $0.utf8.count == 85 && SSHControlPath.isSafeForMultiplexing($0) })
    }

    func testSafeMasterOptionsAreUnchanged() {
        let path = socketPath()
        XCTAssertEqual(RemoteMetricsCommand.masterOptions(socketPath: path),
            ["-o", "ControlMaster=yes", "-o", "ControlPath=\(path)", "-o", "ControlPersist=no"])
    }

    func testOverlongPathDisablesOnlyMultiplexingWithoutPassingUnsafeValue() {
        let path = "/tmp/docklark-\(sessionID.uuidString)/m-\(generation.uuidString)"
        let options = RemoteMetricsCommand.masterOptions(socketPath: path)
        XCTAssertEqual(options,
            ["-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no"])
        XCTAssertFalse(options.joined(separator: " ").contains(path))
        // The primary caller prefixes these options to its existing login arguments.
        let login = ["-p", "22", "-l", "ops", "--", "example.test"]
        XCTAssertEqual(Array((options + login).suffix(login.count)), login)
        XCTAssertThrowsError(try target(path))
    }

    func testMonitorUsesExactMasterSocketAndKeepsNoReauthenticationPolicy() throws {
        let path = socketPath()
        let value = try target(path)
        XCTAssertEqual(value.socketPath, path)
        XCTAssertEqual(value.generation, generation)
        let index = try XCTUnwrap(value.arguments.firstIndex(of: "-S"))
        XCTAssertEqual(value.arguments[index + 1], path)
        for option in ["ControlMaster=no", "ControlPersist=no", "ProxyCommand=/usr/bin/false",
                       "BatchMode=yes", "StrictHostKeyChecking=yes", "ClearAllForwardings=yes",
                       "ForwardAgent=no", "ForwardX11=no", "PermitLocalCommand=no"] {
            XCTAssertTrue(value.arguments.contains(option), option)
        }
        XCTAssertEqual(Array(value.arguments.prefix(2)), ["-F", "/dev/null"])
    }

    func testHostAndUsernameValidationStillRejectsInvalidTargets() {
        for (host, port, username) in [("-bad", 22, "ops"), ("example.test", 0, "ops"),
                                      ("example.test", 65536, "ops"), ("example.test", 22, "bad user")] {
            XCTAssertThrowsError(try RemoteMonitorTarget(generation: generation, socketPath: socketPath(),
                                                        host: host, port: port, username: username))
        }
    }

    func testTemporarySocketCanBindLinkAndConnectInsidePrivateDirectory() throws {
        let directory = SSHControlPath.sessionDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o700)
        let final = socketPath(directory: directory)
        let temporary = final + temporarySuffix
        XCTAssertLessThanOrEqual(temporary.utf8CString.count, 104)
        let server = makeSocket()
        XCTAssertGreaterThanOrEqual(server, 0)
        guard server >= 0 else { return }
        defer { _ = close(server) }
        var address = try socketAddress(temporary)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                // 显式指定模块，避免 macOS 测试类中的同名实例方法遮蔽 POSIX bind。
                #if canImport(Darwin)
                return Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                return Glibc.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        XCTAssertEqual(bound, 0, "bind errno \(errno)")
        guard bound == 0 else { return }
        XCTAssertEqual(listen(server, 1), 0)
        // Same publish sequence as OpenSSH: bind temporary, link final, unlink temporary.
        XCTAssertEqual(link(temporary, final), 0, "link errno \(errno)")
        XCTAssertEqual(unlink(temporary), 0)
        let client = makeSocket()
        XCTAssertGreaterThanOrEqual(client, 0)
        guard client >= 0 else { return }
        defer { _ = close(client) }
        var destination = try socketAddress(final)
        let connected = withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connected, 0, "connect errno \(errno)")
    }

    func testSystemSSHParsesSafeAndFallbackOptionsWithoutNetworkAccess() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else {
            throw XCTSkip("系统未安装 /usr/bin/ssh；未执行真实 OpenSSH -G 参数验证。")
        }
        let safe = socketPath()
        let unsafe = "/tmp/docklark-\(sessionID.uuidString)/m-\(generation.uuidString)"
        for (path, expectedPath, expectedMaster) in [(safe, safe, true), (unsafe, "none", false)] {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ["-G", "-F", "/dev/null", "-T"] + RemoteMetricsCommand.masterOptions(socketPath: path) +
                ["-o", "ControlMaster=no", "-o", "ControlPath=none", "--", "example.test"]
            process.standardOutput = output; process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            let lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
            let controlPath = lines.first { $0.hasPrefix("controlpath ") }
            if expectedMaster {
                XCTAssertEqual(controlPath, "controlpath \(expectedPath)")
            } else {
                // OpenSSH versions may omit unset strings instead of printing "none".
                XCTAssertTrue(controlPath == nil || controlPath == "controlpath none")
            }
            let accepted = expectedMaster ? ["controlmaster true", "controlmaster yes"] : ["controlmaster false", "controlmaster no"]
            XCTAssertTrue(lines.contains(where: accepted.contains))
        }
    }

    private func target(_ path: String) throws -> RemoteMonitorTarget {
        try RemoteMonitorTarget(generation: generation, socketPath: path, host: "example.test", port: 22, username: "ops")
    }

    private func makeSocket() -> Int32 {
        #if canImport(Darwin)
        socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
    }

    private func socketAddress(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = UInt8(bitPattern: byte) }
        }
        return address
    }
}
