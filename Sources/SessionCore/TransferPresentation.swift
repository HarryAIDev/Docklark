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
            text += L10n.text("transfer_presentation.waiting_s", "\(Int(min(stageElapsed, 86_400)))")
        }
        if upload, isActive, sentBytes > bytes {
            text += L10n.text("transfer_presentation.nqueued_for_sending_progress_reflects_acknowledgment_from_the_remote", "\(ByteCountFormatter.string(fromByteCount: sentBytes, countStyle: .file))")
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
            enter(.preparing, message: upload ? L10n.text("transfer_presentation.waiting_for_remote_rz_handshake") : L10n.text("transfer_presentation.waiting_for_remote_file_information"), at: time)
        case .chooseUpload:
            enter(.preparing, message: L10n.text("transfer_presentation.choose_files_to_upload"), at: time)
        case .fileStarted(let name, let size):
            beginFile(name: name, size: size, at: time)
            enter(.preparing, message: L10n.text("transfer_presentation.waiting_for_the_remote_host_to_accept_file_information"), at: time)
        case .offer(let offer):
            beginFile(name: offer.name, size: offer.size, at: time)
            enter(.preparing, message: L10n.text("transfer_presentation.waiting_for_a_download_folder"), at: time)
        case .sending(let name, let bytes, let total):
            if filename != name || self.total != total { beginFile(name: name, size: total, at: time) }
            sentBytes = bytes
        case .stage(let stage):
            switch stage {
            case .waitingForPeer: enter(.preparing, message: upload ? L10n.text("transfer_presentation.waiting_for_remote_rz_handshake") : L10n.text("transfer_presentation.waiting_for_remote_file_information"), at: time)
            case .offeringFile: enter(.preparing, message: L10n.text("transfer_presentation.waiting_for_the_remote_host_to_accept_file_information"), at: time)
            case .transferring: enter(.transferring, message: upload ? L10n.text("transfer_presentation.uploading") : L10n.text("transfer_presentation.downloading"), at: time)
            case .recovering: enter(.recovering, message: L10n.text("transfer_presentation.resynchronizing_data_stream"), at: time)
            case .waitingForFileEnd: enter(.confirming, message: L10n.text("transfer_presentation.waiting_for_file_end"), at: time)
            case .confirmingFile: enter(.confirming, message: upload ? L10n.text("transfer_presentation.waiting_for_the_remote_host_to_confirm_the_save") : L10n.text("transfer_presentation.saving_file_securely"), at: time)
            case .finishing: enter(.confirming, message: L10n.text("transfer_presentation.waiting_for_batch_completion_acknowledgment"), at: time)
            }
        case .retry(let reason, let offset, let attempt):
            retryCount += 1; bytesPerSecond = 0; sampleTime = time; sampleBytes = bytes
            enter(.recovering, message: L10n.text("transfer_presentation.retransmitting_from_byte_attempt_of_3", "\(reason)", "\(offset)", "\(attempt)"), at: time)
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
            enter(.transferring, message: upload ? L10n.text("transfer_presentation.uploading") : L10n.text("transfer_presentation.downloading"), at: time)
            let elapsed = time - sampleTime
            if elapsed >= 0.25 || (bytes == total && elapsed > 0) {
                bytesPerSecond = Double(max(0, bytes - sampleBytes)) / elapsed
                sampleTime = time; sampleBytes = bytes
            }
            fileFinished = bytes == total
        case .saved(let name): filename = name; enter(.confirming, message: L10n.text("transfer_presentation.saved_waiting_for_batch_completion", "\(name)"), at: time)
        case .completed(let files, let skipped):
            enter(.completed, message: L10n.plural("transfer_presentation.transfer_complete_files_skipped", count: files, "\(skipped)"), at: time)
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
        guard isActive else { return }; phase = .cancelled; message = L10n.text("transfer_presentation.transfer_canceled_by_user_this_session_will_disconnect"); bytesPerSecond = 0
    }
}
