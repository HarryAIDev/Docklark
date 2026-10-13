import Foundation
import SessionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Local test transport ONLY: binary stdin/stdout, diagnostics on stderr; never connects SSH.
let args = Array(CommandLine.arguments.dropFirst())
func diagnostic(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
guard args.count >= 2, ["send", "receive"].contains(args[0]) else {
    diagnostic("Usage: ZModemProbe send FILE... | receive DIRECTORY"); exit(2)
}
let engine = ZModemTransfer()
var finished = false, failed = false
let destination = URL(fileURLWithPath: args[1], isDirectory: true)
engine.onWire = { bytes in FileHandle.standardOutput.write(Data(bytes)) }
engine.onEvent = { event in
    switch event {
    case .offer:
        do { try engine.acceptDownload(in: destination) }
        catch { engine.cancel(reason: error.localizedDescription) }
    case let .completed(files, skipped): diagnostic("DONE \(files) skipped=\(skipped)"); finished = true
    case let .retry(_, offset, attempt): diagnostic("RETRY offset=\(offset) attempt=\(attempt)")
    case let .failed(error): diagnostic("FAIL \(error)"); failed = true; finished = true
    default: break
    }
}
if args[0] == "send" {
    do { try engine.prepareUpload(try args.dropFirst().map { try UploadFile(url: URL(fileURLWithPath: $0)) }) }
    catch { diagnostic(error.localizedDescription); exit(2) }
}
while !finished {
    // availableData returns promptly rather than waiting to fill a whole requested block.
    let data = FileHandle.standardInput.availableData
    if data.isEmpty { diagnostic("EOF before completion"); exit(1) }
    engine.consume(Array(data))
}
exit(failed ? 1 : 0)
