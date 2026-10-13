import Foundation

/// Presentation state only; the ZMODEM engine remains the authority on protocol completion.
public struct TransferPresentation: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, preparing, transferring, recovering, confirming, completed, failed, interrupted, cancelled
    }
    public private(set) var batchID = UUID()
    public private(set) var phase: Phase = .idle
    public private(set) var upload = false
    public private(set) var filename = ""
    public private(set) var total: Int64?
    /// For uploads this is the remote-confirmed offset, not bytes queued for writing.
    public private(set) var bytes: Int64 = 0
    public private(set) var sentBytes: Int64 = 0
    public private(set) var bytesPerSecond: Double = 0
    public private(set) var message = ""
    public private(set) var notice: String?
    public private(set) var stageElapsed: TimeInterval = 0
    public private(set) var retryCount = 0
    public var localDirectory: URL?
    private var sampleTime: TimeInterval = 0
    private var sampleBytes: Int64 = 0
    private var byteChangeTime: TimeInterval = 0
    private var phaseStarted: TimeInterval = 0
    private var fileFinished = false
    public init() {}
    public var isActive: Bool { [.preparing, .transferring, .recovering, .confirming].contains(phase) }
    public var mayAutoClose: Bool { phase == .completed && notice == nil }
    public var fraction: Double {
        if phase == .completed { return 1 }
        guard let total else { return 0 }
        if total == 0 { return phase == .transferring || phase == .confirming ? 1 : 0 }
        return min(1, max(0, Double(bytes) / Double(total)))
    }
    public var statusText: String {
        var text = message
        if [.preparing, .recovering, .confirming].contains(phase), stageElapsed >= 1 {
            text += "（已等待 \(Int(min(stageElapsed, 86_400))) 秒）"
        }
        if upload, isActive, sentBytes > bytes {
            text += "\n已交给发送队列：\(ByteCountFormatter.string(fromByteCount: sentBytes, countStyle: .file))；进度以远端确认为准。"
        }
        if let notice { text += "\n" + notice }
        return text
    }
    private mutating func enter(_ next: Phase, message: String, at time: TimeInterval) {
        if next != phase || self.message != message { phaseStarted = time; stageElapsed = 0 }
        phase = next; self.message = message
    }
    public mutating func beginFile(name: String, size: Int64, at time: TimeInterval) {
        filename = name; total = size; bytes = 0; sentBytes = 0; bytesPerSecond = 0
        sampleTime = time; sampleBytes = 0; byteChangeTime = time; fileFinished = false
    }
    public mutating func tick(at time: TimeInterval) {
        guard isActive else { return }
        stageElapsed = max(0, time - phaseStarted)
        if time - byteChangeTime > 2 { bytesPerSecond = 0 }
    }
    public mutating func consume(_ event: ZTransferEvent, at time: TimeInterval) {
        switch event {
        case .started(let upload):
            self = Self(); self.upload = upload; sampleTime = time; byteChangeTime = time
            enter(.preparing, message: upload ? "等待远端 rz 握手" : "等待远端文件信息", at: time)
        case .chooseUpload:
            enter(.preparing, message: "请选择上传文件", at: time)
        case .fileStarted(let name, let size):
            beginFile(name: name, size: size, at: time)
            enter(.preparing, message: "等待远端确认文件信息", at: time)
        case .offer(let offer):
            beginFile(name: offer.name, size: offer.size, at: time)
            enter(.preparing, message: "等待选择保存目录", at: time)
        case .sending(let name, let bytes, let total):
            if filename != name || self.total != total { beginFile(name: name, size: total, at: time) }
            sentBytes = bytes
        case .stage(let stage):
            switch stage {
            case .waitingForPeer: enter(.preparing, message: upload ? "等待远端 rz 握手" : "等待远端文件信息", at: time)
            case .offeringFile: enter(.preparing, message: "等待远端确认文件信息", at: time)
            case .transferring: enter(.transferring, message: upload ? "正在上传" : "正在下载", at: time)
            case .recovering: enter(.recovering, message: "正在重新同步数据流", at: time)
            case .confirmingFile: enter(.confirming, message: upload ? "等待远端保存确认" : "正在安全保存文件", at: time)
            case .finishing: enter(.confirming, message: "等待批次结束确认", at: time)
            }
        case .retry(let reason, let offset, let attempt):
            retryCount += 1; bytesPerSecond = 0; sampleTime = time; sampleBytes = bytes
            enter(.recovering, message: "\(reason)；从 \(offset) 字节重传（第 \(attempt) 次，最多 3 次）", at: time)
        case .progress(let name, let bytes, let total):
            if filename != name || self.total != total || (fileFinished && bytes < self.bytes) {
                beginFile(name: name, size: total, at: time)
                sampleBytes = bytes
            } else if bytes < self.bytes {
                // A rewind is not a new file. Reset rate sampling without discarding metadata.
                sampleTime = time; sampleBytes = bytes; bytesPerSecond = 0
            }
            if bytes != self.bytes { byteChangeTime = time }
            self.bytes = bytes
            enter(.transferring, message: upload ? "正在上传" : "正在下载", at: time)
            let elapsed = time - sampleTime
            if elapsed >= 0.25 || (bytes == total && elapsed > 0) {
                bytesPerSecond = Double(max(0, bytes - sampleBytes)) / elapsed
                sampleTime = time; sampleBytes = bytes
            }
            fileFinished = bytes == total
        case .saved(let name): filename = name; enter(.confirming, message: "已保存：\(name)，等待批次结束", at: time)
        case .completed(let files, let skipped):
            enter(.completed, message: "传输完成：\(files) 个文件；跳过 \(skipped) 个", at: time)
            bytesPerSecond = 0
        case .completionNotice(let text): notice = text
        case .failed(let text):
            enter(phase == .cancelled ? .cancelled : .failed, message: text, at: time); bytesPerSecond = 0
        }
    }
    public mutating func interrupt(_ reason: String) {
        guard isActive else { return }; phase = .interrupted; message = reason; bytesPerSecond = 0
    }
    public mutating func cancel() {
        guard isActive else { return }; phase = .cancelled; message = "用户取消了传输；该会话将断开。"; bytesPerSecond = 0
    }
}
