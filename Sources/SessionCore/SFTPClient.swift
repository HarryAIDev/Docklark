import Foundation

/// One SFTP v3 channel, confined to the worker that creates it. SSH authentication,
/// encryption and host-key checks remain the responsibility of the existing OpenSSH master.
public final class SFTPClient {
    let transport: any SFTPTransport
    let cancellation: SFTPCancellation
    public private(set) var supportsAtomicRename = false
    var requestID: UInt32 = 0
    private let diagnosticID = UUID().uuidString
    private(set) var closed = false
    var readBytes: UInt64 = 0
    var writtenBytes: UInt64 = 0
    var cleanupFactory: ((SFTPCancellation) throws -> SFTPClient)?
    public private(set) var temporaryFileIssues: [SFTPTemporaryFileIssue] = []
    public private(set) var nameConversions: [SFTPNameConversion] = []
    var onNameConversion: ((SFTPNameConversion) -> Void)?
    func recordNameConversion(source: SFTPRemotePath, destination: String) {
        let conversion = SFTPNameConversion(source: source, destination: destination)
        nameConversions.append(conversion); onNameConversion?(conversion)
    }
    var onCleanupIssue: ((SFTPTemporaryFileIssue) -> Void)?

    public convenience init(endpoint: SFTPEndpoint, cancellation: SFTPCancellation) throws {
        try self.init(transport: SFTPProcessTransport(endpoint: endpoint, cancellation: cancellation), cancellation: cancellation)
        cleanupFactory = { token in try SFTPClient(endpoint: endpoint, cancellation: token) }
    }

    func cleanupUpload(_ path: SFTPRemotePath) {
        do {
            if let cleanupFactory {
                let token = SFTPCancellation()
                let deadline = DispatchWorkItem { token.cancel() }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: deadline)
                defer { deadline.cancel() }
                let cleaner = try cleanupFactory(token)
                defer { cleaner.close() }
                try cleaner.remove(path, isDirectory: false)
            } else {
                try remove(path, isDirectory: false)
            }
        } catch SFTPError.remote(2, _) { // Already absent.
        } catch {
            let issue = SFTPTemporaryFileIssue(path: path.display, reason: error.localizedDescription)
            temporaryFileIssues.append(issue); onCleanupIssue?(issue)
        }
    }
    init(transport: any SFTPTransport, cancellation: SFTPCancellation = SFTPCancellation()) throws {
        self.transport = transport; self.cancellation = cancellation
        do {
            try transport.send(Data([1]) + SFTPWire.uint32(3))
            var reader = SFTPReader(try transport.receive())
            guard try reader.byte() == 2, try reader.uint32() == 3 else { throw SFTPError.unsupportedVersion }
            var extensions = 0
            while reader.remaining > 0 {
                extensions += 1; guard extensions <= 1024 else { throw SFTPError.limit }
                let name = try reader.data(); let version = try reader.data()
                if name == Data("posix-rename@openssh.com".utf8), version == Data("1".utf8) { supportsAtomicRename = true }
            }
            RuntimeLog.shared.record(.info, "sftp", "protocol_ready", fields: ["client": diagnosticID,
                "version": "3", "extensions": String(extensions)])
        } catch {
            RuntimeLog.shared.record(.error, "sftp", "protocol_failed",
                fields: RuntimeLog.errorFields(error).merging(["client": diagnosticID]) { _, new in new })
            transport.close(); throw error
        }
    }
    public func close() {
        guard !closed else { return }; closed = true
        transport.close()
        RuntimeLog.shared.record(.info, "sftp", "client_closed", fields: ["client": diagnosticID,
            "requests": String(requestID), "read_bytes": String(readBytes), "written_bytes": String(writtenBytes)])
    }
    deinit { close() }

    private func request(_ type: UInt8, _ body: Data, expecting expected: UInt8) throws -> SFTPReader {
        do {
            let reader = try performRequest(type, body, expecting: expected)
            // Do not log packet-level reads/writes, directory pages or repeated stat calls.
            if ![4, 5, 6, 7, 8, 12].contains(type) {
                RuntimeLog.shared.record(.info, "sftp", "operation_completed", fields: ["client": diagnosticID,
                    "operation": Self.operation(type), "request_id": String(requestID)])
            }
            return reader
        } catch {
            var fields = RuntimeLog.errorFields(error)
            fields["client"] = diagnosticID; fields["operation"] = Self.operation(type)
            fields["request_id"] = String(requestID)
            if let value = error as? SFTPError, case .remote(let code, _) = value {
                // EOF and absence probes are normal SFTP v3 control flow.
                if (code == 1 && [5, 12].contains(type)) || (code == 2 && [7, 8].contains(type)) { throw error }
                fields["sftp_status"] = String(code)
            }
            RuntimeLog.shared.record((error as? SFTPError) == .cancelled ? .info : .error,
                                     "sftp", "operation_failed", fields: fields)
            throw error
        }
    }
    private static func operation(_ type: UInt8) -> String {
        switch type {
        case 3: "open_file"
        case 4: "close_handle"
        case 5: "read_file"
        case 6: "write_file"
        case 7, 8: "stat"
        case 11: "open_directory"
        case 12: "read_directory"
        case 13: "remove_file"
        case 14: "make_directory"
        case 15: "remove_directory"
        case 16: "real_path"
        case 18: "rename"
        default: "type_\(type)"
        }
    }
    private func performRequest(_ type: UInt8, _ body: Data, expecting expected: UInt8) throws -> SFTPReader {
        guard !closed else { throw SFTPError.cancelled }
        try cancellation.check(); requestID &+= 1
        try transport.send(Data([type]) + SFTPWire.uint32(requestID) + body)
        return try response(transport.receive(), id: requestID, expecting: expected)
    }
    func response(_ packet: Data, id: UInt32, expecting expected: UInt8) throws -> SFTPReader {
        var reader = SFTPReader(packet)
        let responseType = try reader.byte()
        guard try reader.uint32() == id else { throw SFTPError.invalidPacket }
        if responseType == 101 {
            let code = try reader.uint32()
            let message = String(decoding: try reader.data(), as: UTF8.self)
            _ = try reader.data(); try reader.end()
            guard code == 0 else { throw SFTPError.remote(code, SFTPPath.display(message)) }
            guard expected == 101 else { throw SFTPError.invalidPacket }
            return reader
        }
        guard responseType == expected else { throw SFTPError.invalidPacket }
        return reader
    }
    public func realPath(_ path: SFTPRemotePath) throws -> SFTPRemotePath {
        var reader = try request(16, SFTPWire.path(path), expecting: 104)
        guard try reader.uint32() == 1 else { throw SFTPError.invalidPacket }
        let result = SFTPRemotePath(rawBytes: try reader.data(limit: 16_384)); _ = try reader.data(); _ = try reader.attributes(); try reader.end()
        try SFTPPath.validate(result)
        guard result.isAbsolute else { throw SFTPError.invalidPacket }
        return result
    }
    public func attributes(_ path: SFTPRemotePath) throws -> SFTPAttributes {
        var reader = try request(7, SFTPWire.path(path), expecting: 105)
        let result = try reader.attributes(); try reader.end(); return result
    }
    func attributes(handle: Data) throws -> SFTPAttributes {
        var reader = try request(8, SFTPWire.string(handle), expecting: 105)
        let result = try reader.attributes(); try reader.end(); return result
    }
    func requireAbsent(_ path: SFTPRemotePath) throws {
        do { _ = try attributes(path) }
        catch let error as SFTPError where error.isMissing { return }
        RuntimeLog.shared.record(.warning, "sftp", "destination_exists", fields: ["client": diagnosticID])
        throw SFTPError.collision(SFTPPath.display(path))
    }
    private func handle(_ type: UInt8, body: Data) throws -> Data {
        var reader = try request(type, body, expecting: 102)
        let result = try reader.data(limit: 256); try reader.end(); return result
    }
    func closeHandle(_ handle: Data) throws { _ = try request(4, SFTPWire.string(handle), expecting: 101) }
    public func listDirectory(_ path: SFTPRemotePath) throws -> SFTPDirectoryListing {
        let canonical = try realPath(path)
        let handle = try handle(11, body: SFTPWire.path(canonical))
        var closed = false
        defer { if !closed { try? closeHandle(handle) } }
        var entries: [SFTPEntry] = [], seen = Set<SFTPName>(), pages = 0, observed = 0
        while true {
            pages += 1; guard pages <= SFTPWire.maximumEntries else { throw SFTPError.limit }
            var reader: SFTPReader
            do { reader = try request(12, SFTPWire.string(handle), expecting: 104) }
            catch SFTPError.remote(1, _) { break }
            do {
                let count = Int(try reader.uint32())
                guard count > 0, count <= SFTPWire.maximumEntries - observed else { throw SFTPError.limit }
                observed += count
                for _ in 0..<count {
                    let name = SFTPName(rawBytes: try reader.data(limit: 255)); _ = try reader.data()
                    let attributes = try reader.attributes()
                    if name == "." || name == ".." { continue }
                    try name.validate()
                    guard seen.insert(name).inserted else { throw SFTPError.invalidPacket }
                    entries.append(SFTPEntry(rawName: name, attributes: attributes))
                }
                try reader.end()
            } catch {
                var fields = RuntimeLog.errorFields(error)
                fields["stage"] = "read_directory_entries"; fields["page"] = String(pages)
                fields["parsed_entries"] = String(entries.count)
                fields["failure_kind"] = (error as? SFTPError) == .invalidPath ? "unsafe_name" : "malformed_response"
                RuntimeLog.shared.record(.error, "sftp", "directory_parse_failed", fields: fields)
                throw error
            }
        }
        closed = true; try closeHandle(handle)
        RuntimeLog.shared.record(.info, "sftp", "directory_listed", fields: ["client": diagnosticID,
            "entries": String(entries.count), "pages": String(pages),
            "non_utf8_names": String(entries.filter { $0.rawName.needsConversion }.count)])
        return SFTPDirectoryListing(path: canonical, entries: entries)
    }
    public func makeDirectory(_ path: SFTPRemotePath) throws {
        try requireAbsent(path)
        _ = try request(14, SFTPWire.path(path) + SFTPWire.uint32(4) + SFTPWire.uint32(0o700), expecting: 101)
    }
    public func createEmptyFile(_ path: SFTPRemotePath) throws {
        let handle = try createFile(path)
        do { try closeHandle(handle) }
        catch { cleanupUpload(path); throw error }
    }
    func setPermissions(_ path: SFTPRemotePath, permissions: UInt32) throws {
        _ = try request(9, SFTPWire.path(path) + SFTPWire.uint32(4) + SFTPWire.uint32(permissions & 0o777), expecting: 101)
    }
    /// SFTP v3 RENAME is deliberately used instead of the overwrite-capable posix-rename extension.
    public func rename(_ oldPath: SFTPRemotePath, to newPath: SFTPRemotePath) throws {
        try requireAbsent(newPath)
        _ = try request(18, SFTPWire.path(oldPath) + SFTPWire.path(newPath), expecting: 101)
    }
    /// Directories must be empty. Never implement a GUI delete as a recursive shell command.
    public func remove(_ path: SFTPRemotePath, isDirectory: Bool) throws {
        _ = try request(isDirectory ? 15 : 13, SFTPWire.path(path), expecting: 101)
    }
    public func readSmallFile(_ path: SFTPRemotePath, maximumBytes: Int = SFTPTextSnapshot.maximumBytes) throws -> SFTPTextSnapshot {
        let before = try attributes(path)
        guard before.kind == .file, let size = before.size, size <= maximumBytes else { throw SFTPError.limit }
        let handle = try openRead(path); defer { try? closeHandle(handle) }
        guard try attributes(handle: handle) == before else { throw SFTPError.changedFile(path.display) }
        var data = Data()
        while data.count < size {
            try cancellation.check()
            data.append(try read(handle, offset: UInt64(data.count), count: min(SFTPWire.blockSize, Int(size) - data.count)))
        }
        guard before == (try attributes(path)), before == (try attributes(handle: handle)) else { throw ConfigurationError("文件已变化，请重新打开 / File changed; reopen it") }
        return SFTPTextSnapshot(path: path, attributes: before, data: data, atomicSave: supportsAtomicRename)
    }
    public func saveSmallFile(_ snapshot: SFTPTextSnapshot, data: Data, saveAs: SFTPRemotePath? = nil) throws -> SFTPTextSnapshot {
        guard data.count <= SFTPTextSnapshot.maximumBytes else { throw SFTPError.limit }
        let target = saveAs ?? snapshot.path
        if saveAs == nil {
            guard supportsAtomicRename else { throw ConfigurationError("服务端不支持原子替换，请另存 / Atomic replacement unavailable; use Save As") }
            guard try readSmallFile(snapshot.path).data == snapshot.data,
                  try attributes(snapshot.path) == snapshot.attributes else { throw ConfigurationError("远端文件已变化，未覆盖 / Remote file changed; not overwritten") }
        } else { try requireAbsent(target) }
        let temporary = try target.parent.appending(SFTPName(".docklark-edit-" + UUID().uuidString))
        let handle = try createFile(temporary)
        var committed = false, handleClosed = false
        defer { if !handleClosed { try? closeHandle(handle) }; if !committed { cleanupUpload(temporary) } }
        var offset = 0
        while offset < data.count {
            try cancellation.check(); let end = min(data.count, offset + SFTPWire.blockSize)
            try write(handle, offset: UInt64(offset), data: data.subdata(in: offset..<end)); offset = end
        }
        try closeHandle(handle); handleClosed = true
        var flags: UInt32 = 4, body = Data()
        if let uid = snapshot.attributes.uid, let gid = snapshot.attributes.gid, saveAs == nil {
            flags |= 2; body += SFTPWire.uint32(uid) + SFTPWire.uint32(gid)
        }
        body += SFTPWire.uint32((snapshot.attributes.permissions ?? 0o600) & 0o7777)
        _ = try request(9, SFTPWire.path(temporary) + SFTPWire.uint32(flags) + body, expecting: 101)
        try cancellation.check()
        if saveAs == nil {
            guard try attributes(snapshot.path) == snapshot.attributes, try readSmallFile(snapshot.path).data == snapshot.data else { throw ConfigurationError("远端文件已变化，未覆盖 / Remote file changed; not overwritten") }
            _ = try request(200, SFTPWire.string(Data("posix-rename@openssh.com".utf8)) + SFTPWire.path(temporary) + SFTPWire.path(target), expecting: 101)
        } else { try rename(temporary, to: target) }
        committed = true
        return try readSmallFile(target)
    }
    func openRead(_ path: SFTPRemotePath) throws -> Data {
        try handle(3, body: SFTPWire.path(path) + SFTPWire.uint32(1) + SFTPWire.uint32(0))
    }
    func createFile(_ path: SFTPRemotePath) throws -> Data {
        // WRITE | CREAT | EXCL; no TRUNC, including for the private staging file.
        try handle(3, body: SFTPWire.path(path) + SFTPWire.uint32(0x2A) + SFTPWire.uint32(4) + SFTPWire.uint32(0o600))
    }
    func read(_ handle: Data, offset: UInt64, count: Int) throws -> Data {
        guard (1...SFTPWire.blockSize).contains(count) else { throw SFTPError.limit }
        var reader = try request(5, SFTPWire.string(handle) + SFTPWire.uint64(offset) + SFTPWire.uint32(UInt32(count)), expecting: 103)
        let data = try reader.data(limit: count); try reader.end()
        guard !data.isEmpty else { throw SFTPError.invalidPacket }
        readBytes += UInt64(data.count); return data
    }
    func write(_ handle: Data, offset: UInt64, data: Data) throws {
        guard !data.isEmpty, data.count <= SFTPWire.blockSize else { throw SFTPError.limit }
        _ = try request(6, SFTPWire.string(handle) + SFTPWire.uint64(offset) + SFTPWire.string(data), expecting: 101)
        writtenBytes += UInt64(data.count)
    }
}

// String conveniences encode once; all internal requests use byte paths.
extension SFTPClient {
    public func realPath(_ path: String) throws -> SFTPRemotePath { try realPath(SFTPRemotePath(path)) }
    public func attributes(_ path: String) throws -> SFTPAttributes { try attributes(SFTPRemotePath(path)) }
    public func listDirectory(_ path: String) throws -> SFTPDirectoryListing { try listDirectory(SFTPRemotePath(path)) }
    public func makeDirectory(_ path: String) throws { try makeDirectory(SFTPRemotePath(path)) }
    public func rename(_ path: String, to newPath: String) throws { try rename(SFTPRemotePath(path), to: SFTPRemotePath(newPath)) }
    public func remove(_ path: String, isDirectory: Bool) throws { try remove(SFTPRemotePath(path), isDirectory: isDirectory) }
    func openRead(_ path: String) throws -> Data { try openRead(SFTPRemotePath(path)) }
    func createFile(_ path: String) throws -> Data { try createFile(SFTPRemotePath(path)) }
}
