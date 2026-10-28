import Foundation

public struct ZOffer: Equatable, Sendable {
    public let name: String
    public let size: Int64
}
public enum ZTransferEvent: Sendable {
    case started(upload: Bool)
    case chooseUpload
    case offer(ZOffer)
    /// Upload progress counts only peer-confirmed bytes; download counts validated writes.
    case progress(name: String, bytes: Int64, total: Int64)
    case fileStarted(name: String, size: Int64)
    /// Bytes submitted to the bounded FIFO, NOT a claim that the peer has saved them.
    case sending(name: String, bytes: Int64, total: Int64)
    case stage(ZTransferStage)
    case retry(reason: String, offset: Int64, attempt: Int)
    case saved(String)
    case completed(files: Int, skipped: Int)
    /// Files passed CRC/length checks and ZFIN, but the optional final OO was absent.
    case completionNotice(String)
    /// The host MUST close this SSH session after failure: residual bytes must never reach a shell.
    case failed(String)
}

/// Bounded, single-owner ZMODEM file transport for reliable SSH byte streams.
/// Supports CRC16/CRC32, ZHEX/ZBIN/ZBIN32, ZSINIT, ZCHALLENGE and batch transfers.
/// No ZCOMMAND, cross-connection resume, text conversion or unbounded buffering. All callbacks are synchronous;
/// the host queues writes FIFO and never calls consume recursively from onWire.
public final class ZModemTransfer {
    private enum Phase { case idle, waitInit, chooseUpload, sendOffer, sendAck, sendEOF, sendFinish, receiving, waitOO, failed }
    private enum Payload { case info, attention, data }
    private var phase: Phase = .idle
    private var payload: Payload?
    private var format: ZFormat = .hex
    private var peerFormat: ZFormat = .binary16
    private var buffer: [UInt8] = []
    private var sources: [UploadFile] = []
    private var fileIndex = -1
    private var offset: Int64 = 0
    private var expectedAck: Int64 = 0
    private var acknowledged: Int64 = 0
    /// A ZRPOS starts a short acknowledged segment before normal streaming resumes.
    private var uploadSyncOffset: Int64?
    private var windowBytes = 64 * 1024
    private var recovering = false
    private var recoveryPending = false
    private var recoveryDiscarded = 0
    private var recoveryCANs = 0
    private var batchDiscarded: Int64 = 0
    private var firstErrorCode: String?
    private var failureCode: String?
    private var retries = 0
    private var batchRetries = 0
    private var retryAt = Date.distantPast
    private var progressAt = Date()
    private var batchStarted = ProcessInfo.processInfo.systemUptime
    private var lastStage: ZTransferStage?
    private static let retryLimit = 3
    private static let batchRetryLimit = 12
    static let recoveryByteLimit = 16 * 1024 * 1024
    static let receiveWindowBytes = 32 * 1024
    private static let retryInterval: TimeInterval = 5
    private var sink: DownloadFile?
    private var offered: ZOffer?
    private var totalBatchBytes: Int64 = 0
    private var offerCount = 0
    private var completedCount = 0
    private var skippedCount = 0
    private var ignoredBytes = 0
    private var headerRetries = 0
    private var lastActivity = Date()
    private var pendingSince = Date()
    private var awaitingDecision = false
    private var finishStarted = Date.distantPast
    private var finishReplies = 0
    private var receiveTailProbeAt = Date.distantPast
    private var receiveTailProbes = 0
    private var receivePacketProbes = 0
    private var receivePacketProbeOffset: Int64?
    private var receiveReplayOffset: Int64?
    private var receiveOfferRepeats = 0
    private var completedReceivePosition: UInt32?
    private var duplicateEOFReplies = 0
    public var onWire: (([UInt8]) -> Void)?
    public var onTerminal: (([UInt8]) -> Void)?
    public var onEvent: ((ZTransferEvent) -> Void)?
    public var onDiagnostic: ((ZTransferDiagnostic) -> Void)?
    public var isBusy: Bool { phase != .idle }
    public var hasFailed: Bool { phase == .failed }
    /// Read-only presentation metadata; peer-skipped files must not shift the host's folder display.
    public var currentUploadURL: URL? { sources.indices.contains(fileIndex) ? sources[fileIndex].url : nil }
    public init() {}

    /// Arm a user-confirmed drag upload before the host sends the literal `rz -E\r`.
    public func prepareUpload(_ files: [UploadFile]) throws {
        guard phase == .idle else { throw ConfigurationError(L10n.text("z_modem_transfer.this_session_already_has_an_active_transfer")) }
        try validateSources(files)
        sources = files; phase = .waitInit; pendingSince = Date(); lastActivity = pendingSince
        startBatch(upload: true)
        onEvent?(.fileStarted(name: files[0].name, size: files[0].size))
        stage(.waitingForPeer)
    }
    public func selectUpload(_ files: [UploadFile]) throws {
        guard phase == .chooseUpload else { throw ConfigurationError(L10n.text("z_modem_transfer.the_remote_upload_request_has_expired")) }
        try validateSources(files)
        sources = files; awaitingDecision = false; fileIndex = -1
        sendNextFile()
    }
    public func acceptDownload(in directory: URL) throws {
        guard phase == .receiving, let offered, sink == nil, awaitingDecision else {
            throw ConfigurationError(L10n.text("z_modem_transfer.the_remote_download_request_has_expired"))
        }
        sink = try DownloadFile(directory: directory, name: offered.name, size: offered.size)
        awaitingDecision = false
        lastActivity = Date(); progressAt = lastActivity
        stage(.transferring)
        send(.rpos, position: 0)
        processBuffered()
    }
    public func skipDownload() {
        guard phase == .receiving, awaitingDecision else { return }
        offered = nil; awaitingDecision = false; skippedCount += 1
        send(.skip); processBuffered()
    }
    public func cancel(reason: String = L10n.text("z_modem_transfer.transfer_canceled_by_user_this_session_will_disconnect_other")) {
        fail(reason, code: "user-cancelled")
    }
    public func connectionClosed() {
        sink?.cancel(); sink = nil; sources = []; buffer = []; payload = nil
        uploadSyncOffset = nil
        resetReceiveTail()
        phase = .failed
    }
    public func tick(now: Date = Date()) {
        if phase == .idle {
            // Don't indefinitely hide a shell prompt ending in '*'.
            if !buffer.isEmpty, now.timeIntervalSince(lastActivity) > 0.2 {
                onTerminal?(buffer); buffer.removeAll(keepingCapacity: true)
            }
            return
        }
        guard phase != .failed else { return }
        // Recovery requests themselves are not progress and cannot postpone a
        // download's existing deadline, including a stalled partial subpacket.
        if phase == .receiving, !awaitingDecision, now.timeIntervalSince(progressAt) > 45 {
            fail(L10n.text("z_modem_transfer.zmodem_communication_timed_out_the_transfer_was_stopped_reconnect"), code: "protocol-timeout")
            return
        }
        if let start = uploadSyncOffset, phase == .sendAck, now.timeIntervalSince(retryAt) >= Self.retryInterval {
            let reason = L10n.text("z_modem_transfer.upload_sync_ack_timeout")
            guard registerRetry(reason, code: "upload-sync-timeout") else { return }
            retryAt = now; offset = start
            onEvent?(.retry(reason: reason, offset: start, attempt: retries))
            sendWindow(synchronizing: true)
            return
        }
        if recoveryPending, now.timeIntervalSince(retryAt) >= Self.retryInterval {
            if !recovering, payload == .data, !buffer.isEmpty,
               case .incomplete = ZCodec.parsePacketDetailed(buffer, format: format) {
                requestPacketTail(now: now)
            } else {
                requestRecovery(L10n.text("z_modem_transfer.timed_out_waiting_for_retransmission"), code: "retry-timeout", now: now)
            }
            return
        }
        // Payload completion and shell restoration are different phases. Once every
        // file is committed and peer ZFIN is validated, missing OO cannot corrupt files.
        if phase == .waitOO, now.timeIntervalSince(finishStarted) > 2 {
            completeDownloadWithoutOO()
            processBuffered()
            return
        }
        if phase == .waitInit, now.timeIntervalSince(pendingSince) > 20 {
            fail(L10n.text("z_modem_transfer.no_valid_rz_e_handshake_received_check_that_you"))
        } else if awaitingDecision, now.timeIntervalSince(pendingSince) > 120 {
            fail(L10n.text("z_modem_transfer.file_or_download_folder_selection_timed_out_reconnect_and"))
        } else if !awaitingDecision, now.timeIntervalSince(progressAt) > 45 {
            fail(L10n.text("z_modem_transfer.zmodem_communication_timed_out_the_transfer_was_stopped_reconnect"), code: "protocol-timeout")
        } else if phase == .receiving, !recovering, !recoveryPending, !awaitingDecision, payload == nil,
                  let sink, sink.received == sink.expectedSize,
                  !buffer.isEmpty, buffer.count <= 128,
                  now.timeIntervalSince(max(lastActivity, receiveTailProbeAt)) >= Self.retryInterval,
                  case .incomplete = ZCodec.parseHeader(buffer) {
            // KoKo 3.10.x can retain 1–3 binary header bytes in its UTF-8 splitter.
            // lrzsz answers ZACK at the validated end offset by repeating ZEOF,
            // flushing the retained suffix. Keep the prefix and validate the full
            // header normally; an ACK is not permission to publish this file.
            guard registerRetry(L10n.text("z_modem_transfer.requesting_file_end"), code: "receive-tail-stalled") else { return }
            receiveTailProbeAt = now; receiveTailProbes += 1
            stage(.waitingForFileEnd); diagnose("receive-tail-probe")
            send(.ack, position: UInt32(sink.received))
        } else if phase == .receiving, !recovering, !recoveryPending, !awaitingDecision, payload == .data,
                  sink != nil, !buffer.isEmpty,
                  now.timeIntervalSince(lastActivity) >= Self.retryInterval,
                  case .incomplete = ZCodec.parsePacketDetailed(buffer, format: format) {
            // The same UTF-8 buffering can retain a ZCRCW checksum while sz
            // waits for ACK. Request the existing bounded retransmission path
            // from the last CRC-validated write; never ACK unvalidated payload.
            requestPacketTail(now: now)
        }
    }
    public func consume(_ input: [UInt8]) {
        guard phase != .failed else { return }
        // A PTY callback can be much larger than a packet. Process in bounded slices.
        for start in stride(from: 0, to: input.count, by: 8192) {
            guard phase != .failed else { return }
            buffer.append(contentsOf: input[start..<min(start + 8192, input.count)])
            lastActivity = Date()
            // Parse before enforcing the retained-buffer cap: a maximal escaped packet
            // may arrive in the same callback as the next packet/header.
            processBuffered()
            if buffer.count > TransferLimits.packetBytes * 2 + 128 {
                fail(L10n.text("z_modem_transfer.zmodem_receive_buffer_exceeded_the_limit_the_connection_was")); return
            }
        }
    }
    private func validateSources(_ files: [UploadFile]) throws {
        guard !files.isEmpty, files.count <= TransferLimits.fileCount else {
            throw ConfigurationError(L10n.text("z_modem_transfer.batch_file_count_limit"))
        }
        guard files.reduce(Int64(0), { $0 + $1.size }) <= TransferLimits.batchBytes else {
            throw ConfigurationError(L10n.text("z_modem_transfer.batch_size_limit"))
        }
    }
    private func processBuffered() {
        while !buffer.isEmpty, phase != .failed {
            if phase == .idle || phase == .waitInit {
                guard let star = buffer.firstIndex(of: 42) else {
                    onTerminal?(buffer); buffer.removeAll(keepingCapacity: true); return
                }
                if star > 0 { onTerminal?(Array(buffer.prefix(star))); buffer.removeFirst(star) }
                switch ZCodec.parseHeader(buffer) {
                case .incomplete: return
                case .invalid:
                    onTerminal?([buffer.removeFirst()]); continue
                case let .value(header, used):
                    if header.type == ZFrame.rqinit.rawValue || header.type == ZFrame.rinit.rawValue {
                        buffer.removeFirst(used)
                        if header.type == ZFrame.rinit.rawValue {
                            configurePeer(header)
                            phase = .chooseUpload
                            if sources.isEmpty {
                                awaitingDecision = true; pendingSince = Date()
                                startBatch(upload: true); onEvent?(.chooseUpload)
                            } else { sendNextFile() }
                        } else {
                            if phase == .waitInit { fail(L10n.text("z_modem_transfer.the_remote_transfer_direction_does_not_match_the_drag")); return }
                            phase = .receiving; startBatch(upload: false); sendRInit()
                        }
                        continue
                    }
                    onTerminal?(Array(buffer.prefix(used))); buffer.removeFirst(used); continue
                }
            }
            if phase == .waitOO {
                // Some lrzsz/PTY/JumpServer peers repeat ZFIN or restore the shell
                // without sending OO. Never inject Return/Ctrl-C or kill SSH here.
                while let first = buffer.first, [UInt8(13), 10, 138, 17, 19, 145, 147].contains(first) { buffer.removeFirst() }
                guard !buffer.isEmpty else { return }
                if buffer[0] == 42 {
                    switch ZCodec.parseHeader(buffer) {
                    case .incomplete: return
                    case let .value(header, used) where header.type == ZFrame.fin.rawValue:
                        buffer.removeFirst(used)
                        if finishReplies < 3 { finishReplies += 1; send(.fin) }
                        continue
                    default: break
                    }
                }
                if buffer[0] == 79 {
                    guard buffer.count >= 2 else { return }
                    if buffer[1] == 79 { buffer.removeFirst(2); complete(); continue }
                }
                // Ordinary post-transfer output is replayed unchanged. Remote output
                // goes only to the renderer, never back to the shell input queue.
                completeDownloadWithoutOO()
                continue
            }
            // Eight CAN bytes are standard; five consecutive CAN bytes are sufficient.
            if buffer.count >= 5, buffer.prefix(5).allSatisfy({ $0 == 24 }) {
                fail(L10n.text("z_modem_transfer.the_remote_host_canceled_the_zmodem_transfer")); return
            }
            if recovering {
                guard scanRecoveryHeader() else { return }
                continue
            }
            if let packetKind = payload {
                switch ZCodec.parsePacketDetailed(buffer, format: format) {
                case .incomplete: return
                case let .invalid(error):
                    // Size violations and cancellation are not made harmless by retrying.
                    guard packetKind == .data, error != .packetTooLarge, error != .cancelled else {
                        fail(L10n.text("z_modem_transfer.zmodem_the_transfer_was_stopped", "\(error.message)"), code: error.rawValue); return
                    }
                    requestRecovery(error.message, code: error.rawValue)
                    continue
                case let .value(bytes, end, used):
                    buffer.removeFirst(used)
                    if end.endsFrame { payload = nil }
                    handlePacket(bytes, end: end, kind: packetKind)
                    continue
                }
            }
            guard let star = buffer.firstIndex(of: 42) else {
                // Retain a short possible CAN prefix across arbitrary splits.
                let tail = buffer.reversed().prefix(while: { $0 == 24 }).count
                let remove = buffer.count - tail
                ignoredBytes += remove
                if remove > 0 { buffer.removeFirst(remove) }
                if ignoredBytes > 8192 { fail(L10n.text("z_modem_transfer.too_much_non_protocol_output_received_during_transfer")); return }
                return
            }
            if star > 0 { ignoredBytes += star; buffer.removeFirst(star) }
            if ignoredBytes > 8192 { fail(L10n.text("z_modem_transfer.unable_to_synchronize_the_zmodem_data_stream")); return }
            switch ZCodec.parseHeader(buffer) {
            case .incomplete: return
            case .invalid:
                if phase == .receiving, sink != nil {
                    requestRecovery(L10n.text("z_modem_transfer.header_checksum_mismatch"), code: "invalid-header")
                    continue
                }
                fail(L10n.text("z_modem_transfer.zmodem_header_checksum_mismatch"), code: "invalid-header"); return
            case let .value(header, used):
                buffer.removeFirst(used); ignoredBytes = 0; format = header.format
                handleHeader(header)
            }
        }
    }
    private func handleHeader(_ h: ZHeader) {
        guard let type = ZFrame(rawValue: h.type) else { fail(L10n.text("z_modem_transfer.unsupported_zmodem_frame_received")); return }
        if type == .command { fail(L10n.text("z_modem_transfer.zmodem_remote_command_execution_request_rejected")); return }
        if [.abort, .can, .ferr].contains(type) { fail(L10n.text("z_modem_transfer.the_remote_host_rejected_canceled_or_could_not_write")); return }
        if type == .challenge { send(.ack, position: h.position); return }
        if phase == .receiving {
            switch type {
            case .rqinit: sendRInit()
            case .sinit: payload = .attention
            case .file:
                if let sink {
                    // An EOF retry can leave another ZRINIT in flight when sz
                    // offers the next file. Accept only a repeated offer before
                    // any data: handlePacket still requires identical metadata.
                    guard sink.received == 0, lastStage == .transferring,
                          receiveOfferRepeats < Self.retryLimit else {
                        fail(L10n.text("z_modem_transfer.a_new_file_arrived_before_the_previous_file_finished")); return
                    }
                    receiveOfferRepeats += 1
                } else { resetReceiveTail() }
                payload = .info
            case .data:
                guard let sink else { fail(L10n.text("z_modem_transfer.a_data_frame_arrived_before_the_download_was_accepted")); return }
                let start = Int64(h.position)
                if start != sink.received {
                    guard start < sink.received, sink.received - start <= TransferLimits.packetBytes,
                          start == receivePacketProbeOffset || start == receiveReplayOffset else {
                        requestRecovery(L10n.text("z_modem_transfer.data_offset_mismatch"), code: "data-offset"); return
                    }
                    // The delayed original checksum may have validated a packet
                    // before its requested retransmission arrives. CRC-check the
                    // bounded replay, but never write that prefix twice.
                    receiveReplayOffset = start; receivePacketProbeOffset = nil
                    diagnose("receive-packet-replay")
                } else {
                    receiveReplayOffset = nil; receivePacketProbeOffset = nil
                }
                payload = .data
            case .eof:
                if sink == nil, offered == nil, completedReceivePosition == h.position {
                    // Only the just-committed, probed file may replay its EOF. A
                    // new ZFILE clears this allowance, even for an equal-sized file.
                    guard duplicateEOFReplies < Self.retryLimit else {
                        fail(L10n.text("z_modem_transfer.file_end_repeated_too_many_times"), code: "duplicate-eof-limit"); return
                    }
                    duplicateEOFReplies += 1
                    diagnose("duplicate-eof"); sendRInit(); return
                }
                guard let sink else { fail(L10n.text("z_modem_transfer.no_download_file_is_awaiting_completion")); return }
                guard Int64(h.position) == sink.received else {
                    requestRecovery(L10n.text("z_modem_transfer.end_of_file_offset_mismatch"), code: "eof-offset"); return
                }
                stage(.confirmingFile)
                do {
                    let saved = try sink.finish()
                    completedReceivePosition = receiveTailProbes > 0 || receivePacketProbes > 0 ? h.position : nil
                    self.sink = nil; offered = nil; completedCount += 1
                    clearRecovery(); progressAt = Date()
                    onEvent?(.saved(saved.lastPathComponent)); sendRInit()
                } catch { fail(error.localizedDescription, code: "download-finalize") }
            case .fin:
                guard sink == nil, offered == nil else { fail(L10n.text("z_modem_transfer.the_remote_host_ended_the_session_before_the_file")); return }
                phase = .waitOO; finishStarted = Date(); finishReplies = 0
                stage(.finishing); send(.fin)
            case .freecnt: send(.ack, position: UInt32.max)
            default: fail(L10n.text("z_modem_transfer.frame_is_not_supported_in_the_current_download_state", "\(h.type)"))
            }
            return
        }
        switch type {
        case .rinit:
            configurePeer(h)
            if phase == .sendEOF {
                let file = sources[fileIndex]
                acknowledged = file.size; progressAt = Date()
                onEvent?(.progress(name: file.name, bytes: acknowledged, total: file.size))
                sendNextFile()
            }
            else if phase == .sendOffer {
                headerRetries += 1
                if headerRetries <= 3 { sendOffer() } else { fail(L10n.text("z_modem_transfer.the_remote_host_did_not_accept_the_upload_file")) }
            }
            // Repeated invitations while the user selects files do not reset the UI deadline.
        case .rpos:
            guard [.sendOffer, .sendAck, .sendEOF].contains(phase), sources.indices.contains(fileIndex) else {
                fail(L10n.text("z_modem_transfer.unexpected_file_position_request_received")); return
            }
            let requested = Int64(h.position)
            // A new file always starts at zero. Rewinds within THIS active transfer
            // are error correction, not permission to skip an existing file prefix.
            guard requested <= offset, phase != .sendOffer || requested == 0 else {
                fail(L10n.text("z_modem_transfer.the_remote_host_requested_a_file_position_that_has")); return
            }
            // Old ZRPOS replies can still be in flight while our first recovery
            // segment awaits ACK. Coalesce them without refreshing the deadline.
            if phase == .sendAck, uploadSyncOffset == requested { return }
            if phase != .sendOffer {
                guard registerRetry(L10n.text("z_modem_transfer.the_remote_host_requested_retransmission"), code: "peer-rpos") else { return }
                onEvent?(.retry(reason: L10n.text("z_modem_transfer.the_remote_host_requested_retransmission"), offset: requested, attempt: retries))
            }
            offset = requested; acknowledged = requested; uploadSyncOffset = requested; retryAt = Date()
            progressAt = Date()
            onEvent?(.progress(name: sources[fileIndex].name, bytes: acknowledged, total: sources[fileIndex].size))
            sendWindow(synchronizing: true)
        case .ack:
            // Match first, including the ACK at zero for an empty sync segment.
            if phase == .sendAck, Int64(h.position) == expectedAck {
                uploadSyncOffset = nil
                acknowledged = expectedAck; progressAt = Date(); retries = 0
                onEvent?(.progress(name: sources[fileIndex].name, bytes: acknowledged, total: sources[fileIndex].size))
                if offset == sources[fileIndex].size { sendEOF() } else { sendWindow() }
                return
            }
            // An already acknowledged window can be repeated/delayed by a peer.
            if [.sendAck, .sendEOF].contains(phase), Int64(h.position) <= acknowledged { return }
            fail(L10n.text("z_modem_transfer.upload_acknowledgment_offset_mismatch"), code: "upload-ack-offset")
        case .skip:
            guard phase == .sendOffer else { fail(L10n.text("z_modem_transfer.the_remote_host_skipped_a_file_during_transfer")); return }
            skippedCount += 1; sendNextFile()
        case .fin:
            guard phase == .sendFinish else { fail(L10n.text("z_modem_transfer.the_remote_host_ended_the_upload_early")); return }
            onWire?([79, 79]); complete()
        default: fail(L10n.text("z_modem_transfer.frame_is_not_supported_in_the_current_upload_state", "\(h.type)"))
        }
    }
    private func handlePacket(_ bytes: [UInt8], end: ZEnd, kind: Payload) {
        switch kind {
        case .attention:
            guard end.endsFrame, bytes.count <= 8192 else { fail(L10n.text("z_modem_transfer.unsupported_attention_sequence")); return }
            // Never execute a peer's Attn string. Only acknowledge the protocol frame.
            send(.ack, position: 0)
        case .info:
            guard end.endsFrame, let zero = bytes.firstIndex(of: 0), zero > 0,
                  let name = String(bytes: bytes[..<zero], encoding: .utf8) else {
                fail(L10n.text("z_modem_transfer.invalid_or_non_utf_8_file_name")); return
            }
            let details = bytes.dropFirst(zero + 1).prefix(while: { $0 != 0 })
            let fields = String(decoding: details, as: UTF8.self).split(separator: " ")
            guard let first = fields.first, first.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let size = Int64(first), size >= 0 else {
                fail(L10n.text("z_modem_transfer.invalid_remote_file_size"), code: "invalid-file-size"); return
            }
            guard size <= TransferLimits.fileBytes else {
                fail(L10n.text("transfer_files.zmodem_file_size_limit"), code: "file-size-limit"); return
            }
            do { try SafeTransferName.validate(name) } catch { fail(error.localizedDescription); return }
            let next = ZOffer(name: name, size: size)
            if offered == next { return } // Retransmitted offer while a chooser is open.
            guard offered == nil else { fail(L10n.text("z_modem_transfer.the_remote_host_changed_file_information_while_awaiting_confirmation")); return }
            offerCount += 1; totalBatchBytes += size
            guard offerCount <= TransferLimits.fileCount else {
                fail(L10n.text("z_modem_transfer.batch_file_count_limit"), code: "file-count-limit"); return
            }
            guard totalBatchBytes <= TransferLimits.batchBytes else {
                fail(L10n.text("z_modem_transfer.batch_size_limit"), code: "batch-size-limit"); return
            }
            offered = next; awaitingDecision = true; pendingSince = Date()
            onEvent?(.offer(next))
        case .data:
            guard let sink else { fail(L10n.text("z_modem_transfer.file_data_arrived_without_user_approval")); return }
            let start = receiveReplayOffset ?? sink.received
            let replayed = min(bytes.count, Int(sink.received - start))
            let fresh = replayed == 0 ? bytes : Array(bytes.dropFirst(replayed))
            do { try sink.write(fresh) } catch { fail(error.localizedDescription, code: "download-write"); return }
            let endPosition = start + Int64(bytes.count)
            if receiveReplayOffset != nil { receiveReplayOffset = endPosition < sink.received ? endPosition : nil }
            if !bytes.isEmpty || sink.expectedSize == 0 { clearRecovery() }
            if !fresh.isEmpty || sink.expectedSize == 0 { progressAt = Date() }
            if !recoveryPending { stage(.transferring) }
            onEvent?(.progress(name: sink.name, bytes: sink.received, total: sink.expectedSize))
            if end.needsAck { send(.ack, position: UInt32(endPosition)) }
            if end.endsFrame, sink.received == sink.expectedSize { stage(.waitingForFileEnd) }
        }
    }
    private func sendNextFile() {
        if phase == .sendEOF { completedCount += 1 }
        fileIndex += 1; headerRetries = 0; retries = 0; uploadSyncOffset = nil; progressAt = Date()
        if fileIndex >= sources.count { phase = .sendFinish; stage(.finishing); send(.fin); return }
        offset = 0; acknowledged = 0; expectedAck = 0; phase = .sendOffer
        onEvent?(.fileStarted(name: sources[fileIndex].name, size: sources[fileIndex].size))
        stage(.offeringFile); sendOffer()
    }
    private func sendOffer() {
        guard sources.indices.contains(fileIndex) else { fail(L10n.text("z_modem_transfer.invalid_upload_file_queue")); return }
        let file = sources[fileIndex]
        let remaining = sources[fileIndex...].reduce(Int64(0)) { $0 + $1.size }
        // ZCBIN, management left at default: the peer's `rz -E` rename policy wins.
        let h = ZHeader(type: ZFrame.file.rawValue, bytes: [0, 0, 0, 1], format: peerFormat)
        let info = "\(file.name)\0\(file.size) 0 100600 0 \(sources.count - fileIndex) \(remaining)\0"
        onWire?(ZCodec.header(h) + ZCodec.packet(Array(info.utf8), end: .ackEnd, format: peerFormat))
    }
    private func sendEOF() {
        phase = .sendEOF; stage(.confirmingFile)
        send(.eof, position: UInt32(offset))
    }
    private func sendWindow(synchronizing: Bool = false) {
        guard sources.indices.contains(fileIndex) else { fail(L10n.text("z_modem_transfer.invalid_upload_queue_completion_state")); return }
        let file = sources[fileIndex]
        do {
            // One bounded disk read and one FIFO write per window, rather than 64
            // seek/read/write callbacks. Keep 1 KiB subpackets for legacy lrz peers.
            let data = try file.read(at: offset, count: synchronizing ? min(1024, windowBytes) : windowBytes)
            var wire = ZCodec.header(ZHeader(.data, position: UInt32(offset), format: peerFormat))
            wire.reserveCapacity(data.count * 2 + 2048)
            for start in stride(from: 0, to: max(1, data.count), by: 1024) {
                let stop = min(start + 1024, data.count)
                let bytes = Array(data[start..<stop])
                offset += Int64(bytes.count)
                let last = offset == file.size
                let end: ZEnd = synchronizing ? .ackEnd : (last ? .end : (stop == data.count ? .ackEnd : .stream))
                wire += ZCodec.packet(bytes, end: end, format: peerFormat)
            }
            expectedAck = offset
            phase = !synchronizing && offset == file.size ? .sendEOF : .sendAck
            if phase == .sendEOF { wire += ZCodec.header(ZHeader(.eof, position: UInt32(offset))) }
            stage(.transferring)
            onWire?(wire)
            guard phase != .failed else { return }
            onEvent?(.sending(name: file.name, bytes: offset, total: file.size))
            if phase == .sendEOF { stage(.confirmingFile) }
        } catch { fail(error.localizedDescription, code: "upload-read") }
    }
    private func configurePeer(_ h: ZHeader) {
        peerFormat = (h.bytes[3] & 0x20 != 0) ? .binary32 : .binary16
        let capacity = Int(h.bytes[0]) | (Int(h.bytes[1]) << 8)
        windowBytes = capacity == 0 ? 64 * 1024 : min(64 * 1024, capacity)
    }
    private func startBatch(upload: Bool) {
        batchStarted = ProcessInfo.processInfo.systemUptime; batchRetries = 0
        batchDiscarded = 0; firstErrorCode = nil; failureCode = nil; uploadSyncOffset = nil
        progressAt = Date(); lastStage = nil; clearRecovery()
        resetReceiveTail()
        onEvent?(.started(upload: upload)); diagnose("started")
    }
    private func stage(_ stage: ZTransferStage) {
        guard stage != lastStage else { return }
        lastStage = stage; diagnose(stage.rawValue); onEvent?(.stage(stage))
    }
    private func diagnose(_ code: String) {
        onDiagnostic?(ZTransferDiagnostic(code: code, phase: String(describing: phase),
            format: phase == .receiving ? format : peerFormat,
            offset: sink?.received ?? acknowledged, bufferedBytes: buffer.count,
            retry: batchRetries, elapsed: max(0, ProcessInfo.processInfo.systemUptime - batchStarted),
            firstErrorCode: firstErrorCode, failureCode: failureCode, discardedBytes: batchDiscarded,
            recoveryDiscardedBytes: recoveryDiscarded, expectedSize: sink?.expectedSize ?? offered?.size,
            waitingFor: phase == .receiving ? (payload.map { String(describing: $0) + "-packet" } ?? "header") : "none",
            receiveTailProbes: receiveTailProbes))
    }
    private func resetReceiveTail() {
        receiveTailProbeAt = .distantPast; receiveTailProbes = 0
        receivePacketProbes = 0; receivePacketProbeOffset = nil; receiveReplayOffset = nil; receiveOfferRepeats = 0
        completedReceivePosition = nil; duplicateEOFReplies = 0
    }
    private func clearRecovery() {
        recovering = false; recoveryPending = false; recoveryDiscarded = 0; recoveryCANs = 0; retries = 0
    }
    private func registerRetry(_ reason: String, code: String) -> Bool {
        retries += 1; batchRetries += 1
        if firstErrorCode == nil { firstErrorCode = code }
        diagnose(code)
        guard retries <= Self.retryLimit, batchRetries <= Self.batchRetryLimit else {
            fail(L10n.text("z_modem_transfer.zmodem_retry_limit_reached_last_valid_position_byte_the", "\(reason)", "\(sink?.received ?? acknowledged)"), code: "retry-limit")
            return false
        }
        return true
    }
    private func requestRecovery(_ reason: String, code: String, now: Date = Date()) {
        guard phase == .receiving, let sink else {
            fail(L10n.text("z_modem_transfer.zmodem_retransmission_is_unsafe_at_this_stage", "\(reason)")); return
        }
        guard registerRetry(reason, code: code) else { return }
        recovering = true; recoveryPending = true; payload = nil; retryAt = now
        receivePacketProbeOffset = nil; receiveReplayOffset = nil
        stage(.recovering)
        onEvent?(.retry(reason: reason, offset: sink.received, attempt: retries))
        send(.rpos, position: UInt32(sink.received))
    }
    private func requestPacketTail(now: Date) {
        guard let sink else { return }
        let reason = L10n.text("z_modem_transfer.waiting_for_packet_tail")
        guard registerRetry(reason, code: "receive-packet-stalled") else { return }
        // Retain the partial packet so the delayed ORIGINAL checksum can still
        // validate it. Discarding it on every request would repeat the same
        // deadlock if KoKo also retains the retransmitted packet's checksum.
        recoveryPending = true; retryAt = now
        receivePacketProbes += 1; receivePacketProbeOffset = sink.received
        stage(.recovering)
        onEvent?(.retry(reason: reason, offset: sink.received, attempt: retries))
        send(.rpos, position: UInt32(sink.received))
    }
    /// Search only for a CRC-valid header at the last validated file offset. Never
    /// release discarded protocol bytes to the renderer or shell; bound bytes and time.
    private func scanRecoveryHeader() -> Bool {
        while !buffer.isEmpty, phase != .failed {
            guard let star = buffer.firstIndex(of: 42) else {
                discardRecovery(buffer.count); return false
            }
            if star > 0 { discardRecovery(star) }
            guard phase != .failed else { return false }
            switch ZCodec.parseHeader(buffer) {
            case .incomplete:
                if buffer.count > 128 { discardRecovery(1); continue }
                return false
            case .invalid: discardRecovery(1)
            case let .value(header, used):
                buffer.removeFirst(used); recoveryCANs = 0
                if [ZFrame.command, .abort, .can, .ferr, .fin].contains(where: { $0.rawValue == header.type }) {
                    handleHeader(header); return phase != .failed
                }
                if let sink, Int64(header.position) == sink.received,
                   header.type == ZFrame.data.rawValue || (header.type == ZFrame.eof.rawValue && sink.received == sink.expectedSize) {
                    recovering = false; ignoredBytes = 0; format = header.format
                    handleHeader(header); return phase != .failed
                }
                // Stale frames are discarded under the same cap, not counted as a
                // fresh error for each old subpacket still in flight.
                recoveryDiscarded += used; batchDiscarded += Int64(used)
                if recoveryDiscarded > Self.recoveryByteLimit {
                    fail(L10n.text("z_modem_transfer.recovery_discard_limit"), code: "recovery-byte-limit"); return false
                }
            }
        }
        return false
    }
    private func discardRecovery(_ count: Int) {
        for byte in buffer.prefix(count) {
            recoveryCANs = byte == 24 ? recoveryCANs + 1 : 0
            if recoveryCANs >= 5 { fail(L10n.text("z_modem_transfer.the_remote_host_canceled_the_zmodem_transfer")); return }
        }
        recoveryDiscarded += count; batchDiscarded += Int64(count)
        if recoveryDiscarded > Self.recoveryByteLimit {
            fail(L10n.text("z_modem_transfer.recovery_discard_limit"), code: "recovery-byte-limit"); return
        }
        buffer.removeFirst(count)
    }
    private func send(_ type: ZFrame, position: UInt32 = 0) { onWire?(ZCodec.header(ZHeader(type, position: position))) }
    private func sendRInit() {
        // CANFDX|CANOVIO|CANFC32|ESCCTL, with a nonzero 16-bit segment length.
        send(.rinit, position: 0x63000000 | UInt32(Self.receiveWindowBytes))
    }
    private func completeDownloadWithoutOO() {
        guard phase == .waitOO, sink == nil, offered == nil else { return }
        complete()
        onEvent?(.completionNotice(L10n.text("z_modem_transfer.the_file_was_saved_in_full_the_remote_completion")))
    }
    private func complete() {
        let files = completedCount, skipped = skippedCount
        phase = .idle; payload = nil; sink = nil; offered = nil; sources = []
        fileIndex = -1; offerCount = 0; totalBatchBytes = 0; completedCount = 0; skippedCount = 0
        awaitingDecision = false; ignoredBytes = 0; uploadSyncOffset = nil; clearRecovery(); lastStage = nil
        diagnose("completed")
        resetReceiveTail()
        onEvent?(.completed(files: files, skipped: skipped))
    }
    private func fail(_ message: String, code: String = "protocol-error") {
        guard phase != .failed else { return }
        if firstErrorCode == nil { firstErrorCode = code }
        failureCode = code
        diagnose("failed")
        resetReceiveTail()
        phase = .failed; payload = nil; buffer = []; sink?.cancel(); sink = nil; sources = []
        clearRecovery(); uploadSyncOffset = nil
        onWire?(ZCodec.cancel)
        onEvent?(.failed(message))
    }
}
