import Foundation

/// Presentation state only; the ZMODEM engine remains the authority on protocol completion.
public struct TransferPresentation: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case idle, preparing, transferring, completed, failed, interrupted, cancelled }
    public private(set) var batchID = UUID()
    public private(set) var phase: Phase = .idle
    public private(set) var upload = false
    public private(set) var filename = ""
    public private(set) var total: Int64?
    public private(set) var bytes: Int64 = 0
    public private(set) var bytesPerSecond: Double = 0
    public private(set) var message = ""
    public private(set) var notice: String?
    public var localDirectory: URL?
    private var sampleTime: TimeInterval = 0
    private var sampleBytes: Int64 = 0
    private var fileFinished = false
    public init() {}
    public var isActive: Bool { phase == .preparing || phase == .transferring }
    public var mayAutoClose: Bool { phase == .completed && notice == nil }
    public var fraction: Double {
        if phase == .completed { return 1 }
        guard let total else { return 0 }
        return total == 0 ? (phase == .transferring ? 1 : 0) : min(1, max(0, Double(bytes) / Double(total)))
    }
    public mutating func beginFile(name: String, size: Int64, at time: TimeInterval) {
        filename = name; total = size; bytes = 0; bytesPerSecond = 0
        sampleTime = time; sampleBytes = 0; fileFinished = false
    }
    public mutating func consume(_ event: ZTransferEvent, at time: TimeInterval) {
        switch event {
        case .started(let upload):
            self = Self(); self.upload = upload; phase = .preparing; sampleTime = time
            message = upload ? "准备上传 / 等待文件选择或握手" : "准备下载 / 等待文件信息"
        case .chooseUpload: message = "请选择上传文件"
        case .offer(let offer):
            beginFile(name: offer.name, size: offer.size, at: time); phase = .preparing; message = "等待接收文件"
        case .progress(let name, let bytes, let total):
            if filename != name || self.total != total || bytes < self.bytes || fileFinished {
                // The next file may have exactly the same name and size as the previous one.
                beginFile(name: name, size: total, at: time)
                sampleBytes = bytes
            }
            phase = .transferring; self.bytes = bytes; message = upload ? "正在上传" : "正在下载"
            let elapsed = time - sampleTime
            if elapsed >= 0.25 || (bytes == total && elapsed > 0) {
                bytesPerSecond = Double(max(0, bytes - sampleBytes)) / elapsed
                sampleTime = time; sampleBytes = bytes
            }
            fileFinished = bytes == total
        case .saved(let name): filename = name; message = "已保存：\(name)"
        case .completed(let files, let skipped):
            phase = .completed; message = "传输完成：\(files) 个文件；跳过 \(skipped) 个"
        case .completionNotice(let text): notice = text
        case .failed(let text):
            if phase != .cancelled { phase = .failed }; message = text
        }
    }
    public mutating func interrupt(_ reason: String) {
        guard isActive else { return }; phase = .interrupted; message = reason
    }
    public mutating func cancel() { guard isActive else { return }; phase = .cancelled; message = "用户取消了传输；该会话将断开。" }
}
