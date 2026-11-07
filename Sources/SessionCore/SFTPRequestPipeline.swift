import Foundation

private struct SFTPPendingBlock {
    let offset: UInt64
    let count: Int
    let started = ProcessInfo.processInfo.systemUptime
}

private struct SFTPReadBlock {
    let count: Int
    var bytes = Data()
}

extension SFTPClient {
    static let requestWindow = 64

    private func checkPending(_ pending: [UInt32: SFTPPendingBlock]) throws {
        try cancellation.check()
        let now = ProcessInfo.processInfo.systemUptime
        guard !pending.values.contains(where: { now - $0.started >= transport.operationTimeout }) else {
            throw SFTPError.timeout
        }
    }

    /// A channel remains reusable after a remote STATUS error only once all outstanding
    /// replies have been consumed. Framing, I/O and cancellation failures poison it.
    func uploadContents(_ local: SFTPLocalReadFile, handle: Data,
                        progress: (UInt64) -> Void) throws {
        var offset: UInt64 = 0, pending: [UInt32: SFTPPendingBlock] = [:]
        var failure: SFTPError?
        do {
            try transport.pipeline(nextRequest: {
                try self.checkPending(pending)
                guard failure == nil, pending.count < Self.requestWindow, offset < local.size else { return nil }
                let count = Int(min(UInt64(SFTPWire.blockSize), local.size - offset))
                let bytes = try local.read(offset: offset, count: count)
                self.requestID &+= 1; let id = self.requestID
                pending[id] = SFTPPendingBlock(offset: offset, count: count)
                let body = SFTPWire.string(handle) + SFTPWire.uint64(offset) + SFTPWire.string(bytes)
                offset += UInt64(count)
                return Data([6]) + SFTPWire.uint32(id) + body
            }, onResponse: { packet in
                try self.checkPending(pending)
                var header = SFTPReader(packet); _ = try header.byte(); let id = try header.uint32()
                guard let block = pending.removeValue(forKey: id) else { throw SFTPError.invalidPacket }
                do {
                    _ = try self.response(packet, id: id, expecting: 101)
                    self.writtenBytes += UInt64(block.count); progress(UInt64(block.count))
                } catch let error as SFTPError {
                    guard case .remote = error else { throw error }
                    if failure == nil { failure = error }
                }
            }, isComplete: { pending.isEmpty && (offset == local.size || failure != nil) })
        } catch { close(); throw error }
        if let failure { throw failure }
    }

    func downloadContents(_ handle: Data, size: UInt64, local: SFTPLocalDownload,
                          progress: (UInt64) -> Void) throws {
        try readContents(handle, size: size, onBlock: { try local.write($0) }, progress: progress)
    }

    func readContents(_ handle: Data, size: UInt64, onBlock: (Data) throws -> Void,
                      progress: (UInt64) -> Void) throws {
        var nextOffset: UInt64 = 0, written: UInt64 = 0
        var pending: [UInt32: SFTPPendingBlock] = [:]
        var blockForRequest: [UInt32: UInt64] = [:]
        var blocks: [UInt64: SFTPReadBlock] = [:]
        var gaps: [(UInt64, SFTPPendingBlock)] = []
        var failure: SFTPError?
        do {
            try transport.pipeline(nextRequest: {
                try self.checkPending(pending)
                guard failure == nil, pending.count < Self.requestWindow else { return nil }
                let base: UInt64, request: SFTPPendingBlock
                if !gaps.isEmpty {
                    let gap = gaps.removeFirst(); base = gap.0
                    request = SFTPPendingBlock(offset: gap.1.offset, count: gap.1.count)
                } else {
                    // A partially received or out-of-order block retains its window slot.
                    guard blocks.count < Self.requestWindow, nextOffset < size else { return nil }
                    base = nextOffset
                    let count = Int(min(UInt64(SFTPWire.blockSize), size - nextOffset))
                    request = SFTPPendingBlock(offset: nextOffset, count: count)
                    blocks[base] = SFTPReadBlock(count: count); nextOffset += UInt64(count)
                }
                self.requestID &+= 1; let id = self.requestID
                pending[id] = request; blockForRequest[id] = base
                return Data([5]) + SFTPWire.uint32(id) + SFTPWire.string(handle) +
                    SFTPWire.uint64(request.offset) + SFTPWire.uint32(UInt32(request.count))
            }, onResponse: { packet in
                try self.checkPending(pending)
                var header = SFTPReader(packet); _ = try header.byte(); let id = try header.uint32()
                guard let request = pending.removeValue(forKey: id),
                      let base = blockForRequest.removeValue(forKey: id), var block = blocks[base] else {
                    throw SFTPError.invalidPacket
                }
                do {
                    var reader = try self.response(packet, id: id, expecting: 103)
                    let bytes = try reader.data(limit: request.count); try reader.end()
                    guard !bytes.isEmpty, request.offset == base + UInt64(block.bytes.count) else { throw SFTPError.invalidPacket }
                    self.readBytes += UInt64(bytes.count)
                    if failure != nil { return }
                    block.bytes.append(bytes); blocks[base] = block
                    if bytes.count < request.count {
                        gaps.append((base, SFTPPendingBlock(offset: request.offset + UInt64(bytes.count), count: request.count - bytes.count)))
                    }
                    while let ready = blocks[written], ready.bytes.count == ready.count {
                        try onBlock(ready.bytes); blocks.removeValue(forKey: written)
                        written += UInt64(ready.count); progress(UInt64(ready.count))
                    }
                } catch let error as SFTPError {
                    guard case .remote = error else { throw error }
                    if failure == nil { failure = error }
                }
            }, isComplete: { pending.isEmpty && (written == size || failure != nil) })
        } catch { close(); throw error }
        if let failure { throw failure }
    }
}

extension SFTPClient {
    func relayContents(_ input: Data, size: UInt64, destination: SFTPClient, output: Data,
                       progress: (UInt64) -> Void) throws {
        var offset: UInt64 = 0
        var pending: [UInt32: Int] = [:]
        func drainWrites() throws {
            var failure: SFTPError?
            while !pending.isEmpty {
                let packet = try destination.transport.receive()
                var header = SFTPReader(packet); _ = try header.byte(); let id = try header.uint32()
                guard let count = pending.removeValue(forKey: id) else { throw SFTPError.invalidPacket }
                do {
                    _ = try destination.response(packet, id: id, expecting: 101)
                    destination.writtenBytes += UInt64(count); progress(UInt64(count))
                } catch let error as SFTPError {
                    guard case .remote = error else { throw error }
                    if failure == nil { failure = error }
                }
            }
            if let failure { throw failure }
        }
        try readContents(input, size: size, onBlock: { data in
            try destination.cancellation.check()
            destination.requestID &+= 1; let id = destination.requestID
            pending[id] = data.count
            let body = SFTPWire.string(output) + SFTPWire.uint64(offset) + SFTPWire.string(data)
            try destination.transport.send(Data([6]) + SFTPWire.uint32(id) + body)
            offset += UInt64(data.count)
            if pending.count >= 8 { try drainWrites() }
        }, progress: { _ in })
        try drainWrites()
    }
}
