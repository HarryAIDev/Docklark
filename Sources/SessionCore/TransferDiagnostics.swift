import Foundation

public enum ZTransferStage: String, Equatable, Sendable {
    case waitingForPeer, offeringFile, transferring, recovering, confirmingFile, finishing
}

/// Bounded metadata only: never file contents, paths, terminal input or credentials.
public struct ZTransferDiagnostic: Equatable, Sendable {
    public let code: String
    public let phase: String
    public let format: ZFormat
    public let offset: Int64
    public let bufferedBytes: Int
    public let retry: Int
    public let elapsed: TimeInterval
    public let firstErrorCode: String?
    public let failureCode: String?
    public let discardedBytes: Int64
    public let recoveryDiscardedBytes: Int
    public var fields: [String: String] {
        ["code": code, "phase": phase, "crc": format == .binary32 ? "32" : "16",
         "offset": String(offset), "buffered_bytes": String(bufferedBytes), "retry": String(retry),
         "elapsed_ms": String(Int(elapsed * 1000)), "first_error": firstErrorCode ?? "none",
         "failure": failureCode ?? "none", "discarded_bytes": String(discardedBytes),
         "recovery_discarded_bytes": String(recoveryDiscardedBytes)]
    }
    public var summary: String {
        "code=\(code) phase=\(phase) crc=\(format == .binary32 ? 32 : 16) offset=\(offset) buffer=\(bufferedBytes) retry=\(retry) elapsed=\(String(format: "%.3f", elapsed))s first_error=\(firstErrorCode ?? "none") failure=\(failureCode ?? "none") discarded=\(discardedBytes) recovery_discarded=\(recoveryDiscardedBytes)"
    }
}
