import Foundation

public enum SFTPTransferRequest: Sendable {
    case upload(URL, String), download(String, URL)
    public var diagnosticKind: String { switch self { case .upload: "upload"; case .download: "download" } }
    public var name: String {
        switch self { case .upload(let url, _): url.lastPathComponent; case .download(let path, _): String(path.split(separator: "/").last ?? "") }
    }
    public var description: String {
        switch self { case .upload(let source, let target): L10n.text("sftp_transfers.upload", "\(source.path)", "\(target)"); case .download(let source, let target): L10n.text("sftp_transfers.download", "\(source)", "\(target.path)") }
    }
}

struct SFTPTransferItem: Sendable {
    let components: [String]
    let attributes: SFTPAttributes
}
private struct SFTPTransferPlan {
    var items: [SFTPTransferItem] = []
    var totalBytes: UInt64 = 0
    var totalFiles = 0
    mutating func append(_ components: [String], _ attributes: SFTPAttributes) throws {
        guard items.count < SFTPWire.maximumEntries, components.count <= SFTPWire.maximumDepth else { throw SFTPError.limit }
        guard attributes.kind == .file || attributes.kind == .directory else {
            throw SFTPError.unsupportedFile(SFTPPath.display(components.joined(separator: "/")))
        }
        if attributes.kind == .file {
            guard let size = attributes.size else { throw SFTPError.invalidPacket }
            let (total, overflow) = totalBytes.addingReportingOverflow(size)
            guard !overflow else { throw SFTPError.limit }; totalBytes = total; totalFiles += 1
        }
        items.append(SFTPTransferItem(components: components, attributes: attributes))
    }
}

/// Immutable after preparation. The shared local root owns an immutable directory
/// descriptor; workers open their own file handles relative to it with O_NOFOLLOW.
final class SFTPPreparedTransfer: @unchecked Sendable {
    let request: SFTPTransferRequest
    let localParent: SFTPLocalDirectory
    let remoteBase: String
    let files: [SFTPTransferItem]
    let totalBytes: UInt64
    init(request: SFTPTransferRequest, localParent: SFTPLocalDirectory, remoteBase: String,
         files: [SFTPTransferItem], totalBytes: UInt64) {
        self.request = request; self.localParent = localParent; self.remoteBase = remoteBase
        self.files = files; self.totalBytes = totalBytes
    }
    func path(_ item: SFTPTransferItem) throws -> String {
        try item.components.reduce(remoteBase) { try SFTPPath.join($0, $1) }
    }
}

extension SFTPClient {
    private func localPlan(parent: SFTPLocalDirectory, name: String) throws -> SFTPTransferPlan {
        var plan = SFTPTransferPlan()
        func visit(_ directory: SFTPLocalDirectory, _ name: String, _ components: [String]) throws {
            try cancellation.check()
            let attributes = try directory.attributes(name)
            try plan.append(components, attributes)
            if attributes.kind == .directory {
                let child = try directory.openDirectory(name)
                for entry in try child.entries().sorted(by: { $0.name < $1.name }) {
                    try visit(child, entry.name, components + [entry.name])
                }
            }
        }
        try visit(parent, name, [name]); return plan
    }
    private func remotePlan(_ path: String, name: String) throws -> SFTPTransferPlan {
        var plan = SFTPTransferPlan()
        func visit(_ path: String, _ components: [String]) throws {
            try cancellation.check()
            let info = try attributes(path)
            try plan.append(components, info)
            if info.kind == .directory {
                for entry in try listDirectory(path).entries.sorted(by: { $0.name < $1.name }) {
                    try visit(SFTPPath.join(path, entry.name), components + [entry.name])
                }
            }
        }
        try visit(path, [name]); return plan
    }

    func prepare(_ request: SFTPTransferRequest) throws -> SFTPPreparedTransfer {
        try cancellation.check()
        let parent: SFTPLocalDirectory, remoteBase: String, plan: SFTPTransferPlan
        switch request {
        case .upload(let source, let destination):
            guard source.isFileURL else { throw SFTPError.invalidPath }
            let name = source.lastPathComponent; try SFTPPath.validateName(name)
            parent = try SFTPLocalDirectory(url: source.deletingLastPathComponent())
            remoteBase = try realPath(destination)
            try requireAbsent(SFTPPath.join(remoteBase, name))
            plan = try localPlan(parent: parent, name: name)
        case .download(let source, let destination):
            try SFTPPath.validate(source)
            guard source.hasPrefix("/"), let component = source.split(separator: "/").last else { throw SFTPError.invalidPath }
            let name = String(component); try SFTPPath.validateName(name)
            parent = try SFTPLocalDirectory(url: destination); try parent.requireAbsent(name)
            remoteBase = SFTPPath.parent(source); plan = try remotePlan(source, name: name)
        }
        // Preflight the WHOLE tree before the first destination write.
        for item in plan.items where item.attributes.kind == .directory {
            try cancellation.check()
            switch request {
            case .upload:
                try makeDirectory(item.components.reduce(remoteBase) { try SFTPPath.join($0, $1) })
            case .download:
                let directory = try parent.walk(Array(item.components.dropLast()))
                _ = try directory.makeDirectory(item.components.last!)
            }
        }
        return SFTPPreparedTransfer(request: request, localParent: parent, remoteBase: remoteBase,
                                    files: plan.items.filter { $0.attributes.kind == .file }, totalBytes: plan.totalBytes)
    }

    func transfer(_ item: SFTPTransferItem, in plan: SFTPPreparedTransfer,
                  progress: (UInt64) -> Void) throws {
        try cancellation.check()
        let path = try plan.path(item)
        let directory = try plan.localParent.walk(Array(item.components.dropLast()))
        let name = item.components.last!
        switch plan.request {
        case .upload:
            let local = try directory.openFile(name)
            guard local.size == item.attributes.size else { throw SFTPError.changedFile(SFTPPath.display(path)) }
            let temporary = try SFTPPath.join(SFTPPath.parent(path), ".docklark-\(UUID().uuidString).part")
            var handle: Data?, created = false
            do {
                try requireAbsent(path); handle = try createFile(temporary); created = true
                try uploadContents(local, handle: handle!, progress: progress)
                try local.checkUnchanged()
                let current = handle!; handle = nil; try closeHandle(current)
                try cancellation.check(); try rename(temporary, to: path)
            } catch {
                if let handle { try? closeHandle(handle) }
                if created { try? remove(temporary, isDirectory: false) }
                throw error
            }
        case .download:
            guard try attributes(path).kind == .file else { throw SFTPError.unsupportedFile(SFTPPath.display(path)) }
            let handle = try openRead(path)
            var didClose = false
            defer { if !didClose { try? closeHandle(handle) } }
            let before = try attributes(handle: handle)
            guard before.kind == .file, let size = before.size, size == item.attributes.size else {
                throw SFTPError.changedFile(SFTPPath.display(path))
            }
            let local = try SFTPLocalDownload(directory: directory, name: name)
            do { try downloadContents(handle, size: size, local: local, progress: progress) }
            catch SFTPError.remote(1, _) { throw SFTPError.changedFile(SFTPPath.display(path)) }
            guard try attributes(handle: handle) == before else { throw SFTPError.changedFile(SFTPPath.display(path)) }
            didClose = true; try closeHandle(handle)
            try cancellation.check(); try local.finish()
        }
    }

    private func transferSerially(_ request: SFTPTransferRequest,
                                  progress: @escaping @Sendable (SFTPProgress) -> Void) throws {
        let plan = try prepare(request)
        var bytes: UInt64 = 0, files = 0
        var lastUpdate: TimeInterval = 0
        func report(_ path: String, force: Bool = false) {
            let now = ProcessInfo.processInfo.systemUptime
            guard force || now - lastUpdate >= 0.1 else { return }; lastUpdate = now
            progress(SFTPProgress(completedBytes: bytes, totalBytes: plan.totalBytes, currentPath: path,
                                  completedFiles: files, totalFiles: plan.files.count))
        }
        report(request.description, force: true)
        for item in plan.files {
            let path = try plan.path(item)
            try transfer(item, in: plan) { count in bytes += count; report(path) }
            files += 1; report(path, force: true)
        }
    }
    public func upload(_ source: URL, to remoteDirectory: String,
                       progress: @escaping @Sendable (SFTPProgress) -> Void = { _ in }) throws {
        try transferSerially(.upload(source, remoteDirectory), progress: progress)
    }
    public func download(_ source: String, to localDirectory: URL,
                         progress: @escaping @Sendable (SFTPProgress) -> Void = { _ in }) throws {
        try transferSerially(.download(source, localDirectory), progress: progress)
    }
}
