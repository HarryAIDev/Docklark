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
    public var summary: String {
        "code=\(code) phase=\(phase) crc=\(format == .binary32 ? 32 : 16) offset=\(offset) buffer=\(bufferedBytes) retry=\(retry) elapsed=\(String(format: "%.3f", elapsed))s"
    }
}
