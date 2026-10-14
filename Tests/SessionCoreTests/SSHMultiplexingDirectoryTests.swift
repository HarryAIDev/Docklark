import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import SessionCore

final class SSHMultiplexingDirectoryTests: XCTestCase {
    // 非 Sendable 目录对象仅在当前同步测试内使用和清理，不交给
    // XCTest 的 @MainActor teardown 闭包后再返回给非隔离的调用者。

    func testShortLiteralPathReservesDarwinAliasAndOpenSSHBindSuffix() throws {
        let generation = UUID(), value = try SSHMultiplexingDirectory(generation: generation)
        defer { value.close() }
        XCTAssertEqual(value.generation, generation)
        XCTAssertEqual(value.socketPath, "/tmp/docklark-" + generation.uuidString.replacingOccurrences(of: "-", with: "") + "/m")
        XCTAssertEqual(value.socketPath.utf8.count, 48)
        XCTAssertTrue(SSHControlPath.isSafeForMultiplexing(value.socketPath))
        XCTAssertLessThanOrEqual(("/private" + value.socketPath + ".0123456789abcdef").utf8.count + 1, 104)
        XCTAssertFalse(FileManager.default.fileExists(atPath: value.socketPath), "Reserving the address must not open an SSH/SFTP/exec channel")
    }

    func testDirectoryIsOwnedPrivateAndIndependentOfBridge() throws {
        let value = try SSHMultiplexingDirectory(generation: UUID())
        defer { value.close() }
        var info = stat()
        XCTAssertEqual(lstat(value.directoryPath, &info), 0)
        XCTAssertEqual(info.st_mode & mode_t(0o777), mode_t(0o700))
        XCTAssertEqual(info.st_uid, geteuid())
        XCTAssertNotEqual(value.directoryPath, SSHControlPath.sessionDirectoryPath())
    }

    func testLastUUIDBitDistinguishesReconnectionsWithoutTruncation() throws {
        // Use a random prefix so parallel test invocations cannot collide.
        let token = String(UUID().uuidString.dropLast())
        let a = try SSHMultiplexingDirectory(generation: XCTUnwrap(UUID(uuidString: token + "0")))
        defer { a.close() }
        let b = try SSHMultiplexingDirectory(generation: XCTUnwrap(UUID(uuidString: token + "1")))
        defer { b.close() }
        XCTAssertNotEqual(a.socketPath, b.socketPath)
        a.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.directoryPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.directoryPath))
    }

    func testExistingDirectoryIsRejectedWithoutAdoptingOrDeletingIt() throws {
        let generation = UUID(), value = try SSHMultiplexingDirectory(generation: generation)
        defer { value.close() }
        let marker = URL(fileURLWithPath: value.directoryPath).appendingPathComponent("keep")
        try Data("keep".utf8).write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker); _ = rmdir(value.directoryPath) }
        XCTAssertThrowsError(try SSHMultiplexingDirectory(generation: generation)) {
            XCTAssertEqual($0 as? SSHMultiplexingDirectoryError, .cannotCreate(EEXIST))
        }
        value.close()
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
    }

    func testExistingSymlinkIsRejectedWithoutFollowingIt() throws {
        let target = try SSHMultiplexingDirectory(generation: UUID()), generation = UUID()
        defer { target.close() }
        let path = SSHControlPath.sessionDirectoryPath(id: generation)
        XCTAssertEqual(symlink(target.directoryPath, path), 0)
        defer { _ = unlink(path) }
        XCTAssertThrowsError(try SSHMultiplexingDirectory(generation: generation))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.directoryPath))
    }

    func testCloseAndDeinitAreIdempotentAndDoNotRemoveReplacement() throws {
        let generation = UUID()
        var old: SSHMultiplexingDirectory? = try SSHMultiplexingDirectory(generation: generation)
        defer { old?.close() }
        let path = try XCTUnwrap(old).directoryPath
        old?.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        let replacement = try SSHMultiplexingDirectory(generation: generation)
        defer { replacement.close() }
        old?.close(); old = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacement.directoryPath))
    }

    func testCleanupChecksDirectoryIdentity() throws {
        let value = try SSHMultiplexingDirectory(generation: UUID())
        defer { value.close() }
        let moved = value.directoryPath + "-moved"
        XCTAssertEqual(rename(value.directoryPath, moved), 0)
        defer { _ = rmdir(moved); _ = rmdir(value.directoryPath) }
        XCTAssertEqual(mkdir(value.directoryPath, 0o700), 0)
        value.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: value.directoryPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved))
    }

    func testDeinitRemovesEmptyDirectory() throws {
        var value: SSHMultiplexingDirectory? = try SSHMultiplexingDirectory(generation: UUID())
        let path = try XCTUnwrap(value).directoryPath
        value = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testRealUnixSocketBindingAndOpenSSHTemporaryNameFit() throws {
        let value = try SSHMultiplexingDirectory(generation: UUID())
        defer { value.close() }
        for path in [value.socketPath, value.socketPath + ".0123456789abcdef"] {
            #if canImport(Darwin)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            XCTAssertGreaterThanOrEqual(fd, 0)
            guard fd >= 0 else { return }
            defer { _ = close(fd); _ = unlink(path) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8) + [0]
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            XCTAssertLessThanOrEqual(bytes.count, capacity)
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                raw.copyBytes(from: bytes)
            }
            #if canImport(Darwin)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            #endif
            let result = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    // 显式指定模块，避免 macOS 测试类中的同名实例方法遮蔽 POSIX bind。
                    #if canImport(Darwin)
                    return Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    #else
                    return Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    #endif
                }
            }
            XCTAssertEqual(result, 0, "bind errno: \(errno)")
            XCTAssertEqual(listen(fd, 1), 0)
        }
    }
}
