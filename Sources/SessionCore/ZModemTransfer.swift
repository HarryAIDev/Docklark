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
    private var windowBytes = 64 * 1024
    private var recovering = false
    private var recoveryPending = false
    private var recoveryDiscarded = 0
    private var recoveryCANs = 0
    private var retries = 0
    private var batchRetries = 0
    private var retryAt = Date.distantPast
    private var progressAt = Date()
    private var batchStarted = ProcessInfo.processInfo.systemUptime
    private var lastStage: ZTransferStage?
    private static let retryLimit = 3
    private static let batchRetryLimit = 12
    private static let recoveryByteLimit = 1024 * 1024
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
        guard phase == .idle else { throw ConfigurationError("本会话已有传输任务。") }
        try validateSources(files)
        sources = files; phase = .waitInit; pendingSince = Date(); lastActivity = pendingSince
        startBatch(upload: true)
        onEvent?(.fileStarted(name: files[0].name, size: files[0].size))
        stage(.waitingForPeer)
    }
    public func selectUpload(_ files: [UploadFile]) throws {
        guard phase == .chooseUpload else { throw ConfigurationError("远端上传请求已失效。") }
        try validateSources(files)
        sources = files; awaitingDecision = false; fileIndex = -1
        sendNextFile()
    }
    public func acceptDownload(in directory: URL) throws {
        guard phase == .receiving, let offered, sink == nil, awaitingDecision else {
            throw ConfigurationError("远端下载请求已失效。")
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
    public func cancel(reason: String = "用户取消了传输；该会话将断开，其他会话不受影响。") {
        fail(reason)
    }
    public func connectionClosed() {
        sink?.cancel(); sink = nil; sources = []; buffer = []; payload = nil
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
        if recoveryPending, now.timeIntervalSince(retryAt) >= Self.retryInterval {
            requestRecovery("等待重传超时", code: "retry-timeout", now: now)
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
            fail("未等到 rz -E 的有效握手：请检查是否已进入目标主机 shell、远端命令和上传权限。")
        } else if awaitingDecision, now.timeIntervalSince(pendingSince) > 120 {
            fail("选择文件或下载目录超时，请重新连接后重试。")
        } else if !awaitingDecision, now.timeIntervalSince(progressAt) > 45 {
            fail("ZMODEM 通信超时；已停止传输，请重连后重试。")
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
                fail("ZMODEM 接收缓冲超限，连接已停止。"); return
            }
        }
    }
    private func validateSources(_ files: [UploadFile]) throws {
        guard !files.isEmpty, files.count <= TransferLimits.fileCount,
              files.reduce(Int64(0), { $0 + $1.size }) <= TransferLimits.batchBytes else {
            throw ConfigurationError("每批限 1～256 个普通文件、合计不超过 2 GiB。")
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
                            if phase == .waitInit { fail("远端传输方向与拖拽上传不一致。"); return }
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
                fail("远端取消了 ZMODEM 传输。"); return
            }
            if recovering {
                guard scanRecoveryHeader() else { return }
                continue
            }
            if let packetKind = payload {
                switch ZCodec.parsePacketDetailed(buffer, format: format) {
                case .incomplete: return
                case let .invalid(error):
                    diagnose(error.rawValue)
                    // Size violations and cancellation are not made harmless by retrying.
                    guard packetKind == .data, error != .packetTooLarge, error != .cancelled else {
                        fail("ZMODEM \(error.message)，已停止传输。"); return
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
                if ignoredBytes > 8192 { fail("传输期间收到过多非协议输出。"); return }
                return
            }
            if star > 0 { ignoredBytes += star; buffer.removeFirst(star) }
            if ignoredBytes > 8192 { fail("无法同步 ZMODEM 数据流。"); return }
            switch ZCodec.parseHeader(buffer) {
            case .incomplete: return
            case .invalid:
                if phase == .receiving, sink != nil {
                    requestRecovery("帧头校验失败", code: "invalid-header")
                    continue
                }
                diagnose("invalid-header"); fail("ZMODEM 帧头校验失败。"); return
            case let .value(header, used):
                buffer.removeFirst(used); ignoredBytes = 0; format = header.format
                handleHeader(header)
            }
        }
    }
    private func handleHeader(_ h: ZHeader) {
        guard let type = ZFrame(rawValue: h.type) else { fail("收到不支持的 ZMODEM 帧。"); return }
        if type == .command { fail("拒绝 ZMODEM 远程命令执行请求。"); return }
        if [.abort, .can, .ferr].contains(type) { fail("远端拒绝、取消或无法写入文件。"); return }
        if type == .challenge { send(.ack, position: h.position); return }
        if phase == .receiving {
            switch type {
            case .rqinit: sendRInit()
            case .sinit: payload = .attention
            case .file:
                guard sink == nil else { fail("上一文件尚未结束就收到新文件。"); return }
                payload = .info
            case .data:
                guard let sink else { fail("未确认下载文件就收到数据帧。"); return }
                guard Int64(h.position) == sink.received else {
                    requestRecovery("数据偏移不一致", code: "data-offset"); return
                }
                payload = .data
            case .eof:
                guard let sink else { fail("没有待结束的下载文件。"); return }
                guard Int64(h.position) == sink.received else {
                    requestRecovery("文件结束位置不一致", code: "eof-offset"); return
                }
                stage(.confirmingFile)
                do {
                    let saved = try sink.finish()
                    self.sink = nil; offered = nil; completedCount += 1
                    clearRecovery(); progressAt = Date()
                    onEvent?(.saved(saved.lastPathComponent)); sendRInit()
                } catch { fail(error.localizedDescription) }
            case .fin:
                guard sink == nil, offered == nil else { fail("文件尚未完成，远端提前结束会话。"); return }
                phase = .waitOO; finishStarted = Date(); finishReplies = 0
                stage(.finishing); send(.fin)
            case .freecnt: send(.ack, position: UInt32.max)
            default: fail("当前下载状态不支持帧 \(h.type)。")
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
                if headerRetries <= 3 { sendOffer() } else { fail("远端未接受上传文件信息。") }
            }
            // Repeated invitations while the user selects files do not reset the UI deadline.
        case .rpos:
            guard [.sendOffer, .sendAck, .sendEOF].contains(phase), sources.indices.contains(fileIndex) else {
                fail("收到意外的文件位置请求。"); return
            }
            let requested = Int64(h.position)
            // A new file always starts at zero. Rewinds within THIS active transfer
            // are error correction, not permission to skip an existing file prefix.
            guard requested <= offset, phase != .sendOffer || requested == 0 else {
                fail("远端请求了尚未发送的文件位置，不支持跨连接断点续传。"); return
            }
            if phase != .sendOffer {
                guard registerRetry("远端请求重传", code: "peer-rpos") else { return }
                onEvent?(.retry(reason: "远端请求重传", offset: requested, attempt: retries))
            }
            offset = requested; acknowledged = requested
            progressAt = Date()
            onEvent?(.progress(name: sources[fileIndex].name, bytes: acknowledged, total: sources[fileIndex].size))
            sendWindow()
        case .ack:
            // An already acknowledged window can be repeated/delayed by a peer.
            if [.sendAck, .sendEOF].contains(phase), Int64(h.position) <= acknowledged { return }
            guard phase == .sendAck, Int64(h.position) == expectedAck else { fail("上传确认位置不一致。"); return }
            acknowledged = expectedAck; progressAt = Date(); retries = 0
            onEvent?(.progress(name: sources[fileIndex].name, bytes: acknowledged, total: sources[fileIndex].size))
            sendWindow()
        case .skip:
            guard phase == .sendOffer else { fail("传输期间远端跳过文件。"); return }
            skippedCount += 1; sendNextFile()
        case .fin:
            guard phase == .sendFinish else { fail("远端提前结束上传。"); return }
            onWire?([79, 79]); complete()
        default: fail("当前上传状态不支持帧 \(h.type)。")
        }
    }
    private func handlePacket(_ bytes: [UInt8], end: ZEnd, kind: Payload) {
        switch kind {
        case .attention:
            guard end.endsFrame, bytes.count <= 8192 else { fail("不支持的注意力序列。"); return }
            // Never execute a peer's Attn string. Only acknowledge the protocol frame.
            send(.ack, position: 0)
        case .info:
            guard end.endsFrame, let zero = bytes.firstIndex(of: 0), zero > 0,
                  let name = String(bytes: bytes[..<zero], encoding: .utf8) else {
                fail("无效或非 UTF-8 的文件名。"); return
            }
            let details = bytes.dropFirst(zero + 1).prefix(while: { $0 != 0 })
            let fields = String(decoding: details, as: UTF8.self).split(separator: " ")
            guard let first = fields.first, first.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let size = Int64(first), size >= 0, size <= TransferLimits.fileBytes else {
                fail("远端文件大小无效或超过 512 MiB。"); return
            }
            do { try SafeTransferName.validate(name) } catch { fail(error.localizedDescription); return }
            let next = ZOffer(name: name, size: size)
            if offered == next { return } // Retransmitted offer while a chooser is open.
            guard offered == nil else { fail("等待确认时远端改变了文件信息。"); return }
            offerCount += 1; totalBatchBytes += size
            guard offerCount <= TransferLimits.fileCount, totalBatchBytes <= TransferLimits.batchBytes else {
                fail("批次超过文件数量或总大小上限。"); return
            }
            offered = next; awaitingDecision = true; pendingSince = Date()
            onEvent?(.offer(next))
        case .data:
            guard let sink else { fail("未获用户同意就收到文件数据。"); return }
            do { try sink.write(bytes) } catch { fail(error.localizedDescription); return }
            if !bytes.isEmpty || sink.expectedSize == 0 { clearRecovery(); progressAt = Date() }
            if !recoveryPending { stage(.transferring) }
            onEvent?(.progress(name: sink.name, bytes: sink.received, total: sink.expectedSize))
            if end.needsAck { send(.ack, position: UInt32(sink.received)) }
        }
    }
    private func sendNextFile() {
        if phase == .sendEOF { completedCount += 1 }
        fileIndex += 1; headerRetries = 0; retries = 0; progressAt = Date()
        if fileIndex >= sources.count { phase = .sendFinish; stage(.finishing); send(.fin); return }
        offset = 0; acknowledged = 0; expectedAck = 0; phase = .sendOffer
        onEvent?(.fileStarted(name: sources[fileIndex].name, size: sources[fileIndex].size))
        stage(.offeringFile); sendOffer()
    }
    private func sendOffer() {
        guard sources.indices.contains(fileIndex) else { fail("上传文件队列无效。"); return }
        let file = sources[fileIndex]
        let remaining = sources[fileIndex...].reduce(Int64(0)) { $0 + $1.size }
        // ZCBIN, management left at default: the peer's `rz -E` rename policy wins.
        let h = ZHeader(type: ZFrame.file.rawValue, bytes: [0, 0, 0, 1], format: peerFormat)
        let info = "\(file.name)\0\(file.size) 0 100600 0 \(sources.count - fileIndex) \(remaining)\0"
        onWire?(ZCodec.header(h) + ZCodec.packet(Array(info.utf8), end: .ackEnd, format: peerFormat))
    }
    private func sendWindow() {
        guard sources.indices.contains(fileIndex) else { fail("上传队列结束状态无效。"); return }
        let file = sources[fileIndex]
        do {
            // One bounded disk read and one FIFO write per window, rather than 64
            // seek/read/write callbacks. Keep 1 KiB subpackets for legacy lrz peers.
            let data = try file.read(at: offset, count: windowBytes)
            var wire = ZCodec.header(ZHeader(.data, position: UInt32(offset), format: peerFormat))
            wire.reserveCapacity(data.count * 2 + 2048)
            for start in stride(from: 0, to: max(1, data.count), by: 1024) {
                let stop = min(start + 1024, data.count)
                let bytes = Array(data[start..<stop])
                offset += Int64(bytes.count)
                let last = offset == file.size
                let end: ZEnd = last ? .end : (stop == data.count ? .ackEnd : .stream)
                wire += ZCodec.packet(bytes, end: end, format: peerFormat)
            }
            expectedAck = offset
            phase = offset == file.size ? .sendEOF : .sendAck
            if phase == .sendEOF { wire += ZCodec.header(ZHeader(.eof, position: UInt32(offset))) }
            stage(.transferring)
            onWire?(wire)
            guard phase != .failed else { return }
            onEvent?(.sending(name: file.name, bytes: offset, total: file.size))
            if phase == .sendEOF { stage(.confirmingFile) }
        } catch { fail(error.localizedDescription) }
    }
    private func configurePeer(_ h: ZHeader) {
        peerFormat = (h.bytes[3] & 0x20 != 0) ? .binary32 : .binary16
        let capacity = Int(h.bytes[0]) | (Int(h.bytes[1]) << 8)
        windowBytes = capacity == 0 ? 64 * 1024 : min(64 * 1024, capacity)
    }
    private func startBatch(upload: Bool) {
        batchStarted = ProcessInfo.processInfo.systemUptime; batchRetries = 0
        progressAt = Date(); lastStage = nil; clearRecovery()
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
            retry: batchRetries, elapsed: max(0, ProcessInfo.processInfo.systemUptime - batchStarted)))
    }
    private func clearRecovery() {
        recovering = false; recoveryPending = false; recoveryDiscarded = 0; recoveryCANs = 0; retries = 0
    }
    private func registerRetry(_ reason: String, code: String) -> Bool {
        retries += 1; batchRetries += 1
        diagnose(code)
        guard retries <= Self.retryLimit, batchRetries <= Self.batchRetryLimit else {
            fail("ZMODEM 重试达到上限：\(reason)；最后有效位置 \(sink?.received ?? acknowledged) 字节，已安全停止连接。")
            return false
        }
        return true
    }
    private func requestRecovery(_ reason: String, code: String, now: Date = Date()) {
        guard phase == .receiving, let sink else {
            fail("ZMODEM \(reason)，当前阶段不能安全重传。"); return
        }
        guard registerRetry(reason, code: code) else { return }
        recovering = true; recoveryPending = true; payload = nil; retryAt = now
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
                recoveryDiscarded += used
                if recoveryDiscarded > Self.recoveryByteLimit {
                    fail("ZMODEM 重同步丢弃数据超过 1 MiB 上限，已停止连接。"); return false
                }
            }
        }
        return false
    }
    private func discardRecovery(_ count: Int) {
        for byte in buffer.prefix(count) {
            recoveryCANs = byte == 24 ? recoveryCANs + 1 : 0
            if recoveryCANs >= 5 { fail("远端取消了 ZMODEM 传输。"); return }
        }
        recoveryDiscarded += count
        if recoveryDiscarded > Self.recoveryByteLimit {
            fail("ZMODEM 重同步丢弃数据超过 1 MiB 上限，已停止连接。"); return
        }
        buffer.removeFirst(count)
    }
    private func send(_ type: ZFrame, position: UInt32 = 0) { onWire?(ZCodec.header(ZHeader(type, position: position))) }
    private func sendRInit() { send(.rinit, position: 0x63000000) } // CANFDX|CANOVIO|CANFC32|ESCCTL
    private func completeDownloadWithoutOO() {
        guard phase == .waitOO, sink == nil, offered == nil else { return }
        complete()
        onEvent?(.completionNotice("文件已完整保存；远端结束确认不完整，已恢复终端。必要时手动按回车，不需重连。"))
    }
    private func complete() {
        let files = completedCount, skipped = skippedCount
        phase = .idle; payload = nil; sink = nil; offered = nil; sources = []
        fileIndex = -1; offerCount = 0; totalBatchBytes = 0; completedCount = 0; skippedCount = 0
        awaitingDecision = false; ignoredBytes = 0; clearRecovery(); lastStage = nil
        diagnose("completed")
        onEvent?(.completed(files: files, skipped: skipped))
    }
    private func fail(_ message: String) {
        guard phase != .failed else { return }
        diagnose("failed")
        phase = .failed; payload = nil; buffer = []; sink?.cancel(); sink = nil; sources = []
        clearRecovery()
        onWire?(ZCodec.cancel)
        onEvent?(.failed(message))
    }
}
