import Foundation
import CSafeFiles
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class DetachedProcessTests: XCTestCase {
    private func run(_ executable: String, _ arguments: [String], input: String = "") throws -> (Int32, String) {
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let args = ([executable] + arguments).map { $0.withCString { strdup($0) } }
        let env: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { args.forEach { free($0) } }
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)); try stdin.fileHandleForWriting.close()
        let pid = (args + [nil]).withUnsafeBufferPointer { args in
            env.withUnsafeBufferPointer { env in
                xs_spawn_detached(executable, args.baseAddress, env.baseAddress,
                    stdin.fileHandleForReading.fileDescriptor, stdout.fileHandleForWriting.fileDescriptor,
                    stderr.fileHandleForWriting.fileDescriptor)
            }
        }
        try stdin.fileHandleForReading.close(); try stdout.fileHandleForWriting.close(); try stderr.fileHandleForWriting.close()
        XCTAssertGreaterThan(pid, 0)
        guard pid > 0 else { throw NSError(domain: "DetachedProcessTests", code: Int(errno)) }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        _ = stderr.fileHandleForReading.readDataToEndOfFile()
        return (xs_wait_child(pid), String(decoding: output, as: UTF8.self))
    }
    func testDetachedChildReadsPipeWithoutControllingTerminal() throws {
        let result = try run("/bin/sh", ["-c", "if ( : </dev/tty ) 2>/dev/null; then exit 23; fi; IFS= read -r value; printf '%s' \"$value\""], input: "pipe-only\n")
        XCTAssertEqual(result.0, 0); XCTAssertEqual(result.1, "pipe-only")
    }
    func testFailedExecIsReapedAndInvalidPIDIsRejected() throws {
        let result = try run("/nonexistent/docklark-test", [])
        XCTAssertEqual(result.0, 127); XCTAssertEqual(result.1, "")
        XCTAssertEqual(xs_wait_child(0), -1)
    }
}
