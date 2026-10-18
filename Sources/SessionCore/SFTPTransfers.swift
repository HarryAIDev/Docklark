import Foundation

public struct SFTPTemporaryFileIssue: Sendable, Equatable {
    public let path: String
    public let reason: String
    public var description: String { L10n.text("terminal_improvements.cleanup_failed", SFTPPath.display(path), SFTPPath.display(reason)) }
}

public enum SFTPTransferRequest: Sendable {
    case upload(URL, SFTPRemotePath), download(SFTPRemotePath, URL)
    public static func upload(_ source: URL, _ target: String) -> Self { .upload(source, SFTPRemotePath(target)) }
    public static func download(_ source: String, _ target: URL) -> Self { .download(SFTPRemotePath(source), target) }
    public var diagnosticKind: String { switch self { case .upload: "upload"; case .download: "download" } }
    public var name: String {
        switch self { case .upload(let url, _): url.lastPathComponent; case .download(let path, _): path.lastName?.display ?? "" }
    }
    public var description: String {
        switch self { case .upload(let source, let target): L10n.text("sftp_transfers.upload", "\(source.path)", "\(target)"); case .download(let source, let target): L10n.text("sftp_transfers.download", "\(source)", "\(target.path)") }
    }
}

struct SFTPTransferItem: Sendable {
    let components: [SFTPName]
    let attributes: SFTPAttributes
    var destinationComponents: [String]? = nil
    var targetComponents: [String] {
        get throws { try destinationComponents ?? components.map { try $0.localString() } }
    }
}
private struct SFTPTransferPlan {
    var items: [SFTPTransferItem] = []
    var totalBytes: UInt64 = 0
    var totalFiles = 0
    mutating func append(_ components: [SFTPName], _ attributes: SFTPAttributes) throws {
        guard items.count < SFTPWire.maximumEntries, components.count <= SFTPWire.maximumDepth else { throw SFTPError.limit }
        guard attributes.kind == .file || attributes.kind == .directory else {
            throw SFTPError.unsupportedFile(SFTPPath.display(components.map(\.display).joined(separator: "/")))
        }
        if attributes.kind == .file {
            guard let size = attributes.size else { throw SFTPError.invalidPacket }
            let (total, overflow) = totalBytes.addingReportingOverflow(size)
            guard !overflow else { throw SFTPError.limit }; totalBytes = total; totalFiles += 1
        }
        items.append(SFTPTransferItem(components: components, attributes: attributes))
    }
}

/// Paths are immutable after preparation; destination claims have their own lock.
/// Workers open their own file handles relative to the pinned root with O_NOFOLLOW.
final class SFTPPreparedTransfer: @unchecked Sendable {
    let request: SFTPTransferRequest
    let localParent: SFTPLocalDirectory
    let remoteBase: SFTPRemotePath
    let files: [SFTPTransferItem]
    let totalBytes: UInt64
    let destinationPath: String
    let isDirectory: Bool
    let claims: SFTPDestinationClaims
    init(request: SFTPTransferRequest, localParent: SFTPLocalDirectory, remoteBase: SFTPRemotePath,
         files: [SFTPTransferItem], totalBytes: UInt64, destinationPath: String,
         isDirectory: Bool, claims: SFTPDestinationClaims) {
        self.request = request; self.localParent = localParent; self.remoteBase = remoteBase
        self.files = files; self.totalBytes = totalBytes
        self.destinationPath = destinationPath; self.isDirectory = isDirectory; self.claims = claims
    }
    func path(_ item: SFTPTransferItem) throws -> SFTPRemotePath {
        let components: [SFTPName]
        switch request { case .upload: components = try item.targetComponents.map { SFTPName($0) }; case .download: components = item.components }
        return try components.reduce(remoteBase) { try $0.appending($1) }
    }
    func localComponents(_ item: SFTPTransferItem) throws -> [String] {
        switch request { case .upload: try item.components.map { try $0.localString() }; case .download: try item.targetComponents }
    }

}

extension SFTPClient {
    private func localPlan(parent: SFTPLocalDirectory, name: String) throws -> SFTPTransferPlan {
        var plan = SFTPTransferPlan()
        func visit(_ directory: SFTPLocalDirectory, _ name: String, _ components: [SFTPName]) throws {
            try cancellation.check()
            let attributes = try directory.attributes(name)
            try plan.append(components, attributes)
            if attributes.kind == .directory {
                let child = try directory.openDirectory(name)
                for entry in try child.entries().sorted(by: { $0.rawName.rawBytes.lexicographicallyPrecedes($1.rawName.rawBytes) }) {
                    try visit(child, entry.name, components + [entry.rawName])
                }
            }
        }
        try visit(parent, name, [SFTPName(name)]); return plan
    }
    private func remotePlan(_ path: SFTPRemotePath, name: SFTPName) throws -> SFTPTransferPlan {
        var plan = SFTPTransferPlan()
        func visit(_ path: SFTPRemotePath, _ components: [SFTPName]) throws {
            try cancellation.check()
            let info = try attributes(path)
            try plan.append(components, info)
            if info.kind == .directory {
                for entry in try listDirectory(path).entries.sorted(by: { $0.rawName.rawBytes.lexicographicallyPrecedes($1.rawName.rawBytes) }) {
                    try visit(path.appending(entry.rawName), components + [entry.rawName])
                }
            }
        }
        try visit(path, [name]); return plan
    }

    func prepare(_ request: SFTPTransferRequest,
                 reserveDestination: @escaping @Sendable (SFTPDestination) -> Bool = { _ in true }) throws -> SFTPPreparedTransfer {
        try cancellation.check()
        let parent: SFTPLocalDirectory, remoteBase: SFTPRemotePath, plan: SFTPTransferPlan
        switch request {
        case .upload(let source, let destination):
            guard source.isFileURL else { throw SFTPError.invalidPath }
            let name = source.lastPathComponent; try SFTPPath.validateName(name)
            parent = try SFTPLocalDirectory(url: source.deletingLastPathComponent())
            remoteBase = try realPath(destination)
            plan = try localPlan(parent: parent, name: name)
        case .download(let source, let destination):
            try SFTPPath.validate(source)
            guard source.isAbsolute, let name = source.lastName else { throw SFTPError.invalidPath }
            try name.validate()
            parent = try SFTPLocalDirectory(url: destination)
            remoteBase = SFTPPath.parent(source); plan = try remotePlan(source, name: name)
        }
        // The whole source tree has now passed preflight. Only target names change.
        let claims = SFTPDestinationClaims(reserve: reserveDestination)
        var directories: [[SFTPName]: [String]] = [:], files: [SFTPTransferItem] = []
        var rootPath = ""
        for var item in plan.items {
            try cancellation.check()
            let sourceParent = Array(item.components.dropLast())
            let targetParent = sourceParent.isEmpty ? [] : directories[sourceParent]!
            let isDirectory = item.attributes.kind == .directory
            let target = try SFTPCopyName.available(item.components.last!.localName, directory: isDirectory, converted: item.components.last!.needsConversion, cancellation: cancellation) { name in
                let components = targetParent + [name]
                let destination: SFTPDestination
                switch request {
                case .upload:
                    let path = try components.reduce(remoteBase) { try $0.appending($1) }
                    destination = .remote(path)
                    try requireAbsent(path)
                    guard claims.claim(destination, owner: item.components) else { throw SFTPError.collision(path.display) }
                    if isDirectory { try transferMutation(at: path) { try makeDirectory(path) } }
                case .download:
                    let directory = try parent.walk(targetParent)
                    let path = directory.url.appendingPathComponent(name).path
                    destination = .local(path)
                    try directory.requireAbsent(name)
                    guard claims.claim(destination, owner: item.components) else { throw SFTPError.collision(SFTPPath.display(path)) }
                    if isDirectory {
                        _ = try directory.makeDirectory(name)
                        if item.components.last!.needsConversion {
                            let source = try item.components.reduce(remoteBase) { try $0.appending($1) }
                            recordNameConversion(source: source, destination: path)
                        }
                    }
                }
                if sourceParent.isEmpty { rootPath = destination.display }
                return components
            }
            if isDirectory { directories[item.components] = target }
            else { item.destinationComponents = target; files.append(item) }
        }
        return SFTPPreparedTransfer(request: request, localParent: parent, remoteBase: remoteBase,
                                    files: files, totalBytes: plan.totalBytes, destinationPath: rootPath,
                                    isDirectory: plan.items.first?.attributes.kind == .directory, claims: claims)
    }

    /// v3 servers commonly return generic FAILURE for a raced MKDIR/RENAME.
    /// Retry only when a destination now exists, never for permission/transport errors.
    private func transferMutation(at path: SFTPRemotePath, operation: () throws -> Void) throws {
        do { try operation() }
        catch let error as SFTPError {
            if case .remote(let code, _) = error, code == 4 || code == 11 {
                do { try requireAbsent(path) }
                catch SFTPError.collision { throw SFTPError.collision(SFTPPath.display(path)) }
                catch { /* Preserve the original error if existence cannot be established. */ }
            }
            throw error
        }
    }

    @discardableResult
    func transfer(_ item: SFTPTransferItem, in plan: SFTPPreparedTransfer,
                  progress: (UInt64) -> Void) throws -> String {
        try cancellation.check()
        let path = try plan.path(item)
        let localComponents = try plan.localComponents(item)
        let directory = try plan.localParent.walk(Array(localComponents.dropLast()))
        let name = localComponents.last!
        switch plan.request {
        case .upload:
            let local = try directory.openFile(name)
            guard local.size == item.attributes.size else { throw SFTPError.changedFile(SFTPPath.display(path)) }
            let temporary = try SFTPPath.join(SFTPPath.parent(path), ".docklark-\(UUID().uuidString).part")
            var handle: Data?, created = false
            do {
                handle = try createFile(temporary); created = true
                try uploadContents(local, handle: handle!, progress: progress)
                try local.checkUnchanged()
                let current = handle!; handle = nil; try closeHandle(current)
                return try SFTPCopyName.available(item.targetComponents.last!, directory: false, cancellation: cancellation) { candidate in
                    let destination = try SFTPPath.join(SFTPPath.parent(path), candidate)
                    guard plan.claims.claim(.remote(destination), owner: item.components) else { throw SFTPError.collision(SFTPPath.display(destination)) }
                    try transferMutation(at: destination) { try rename(temporary, to: destination) }
                    return destination.display
                }
            } catch {
                if let handle { try? closeHandle(handle) }
                if created { cleanupUpload(temporary) }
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
            let local = try SFTPLocalDownload(directory: directory, name: name, allowExisting: true, converted: item.components.last!.needsConversion)
            do { try downloadContents(handle, size: size, local: local, progress: progress) }
            catch SFTPError.remote(1, _) { throw SFTPError.changedFile(SFTPPath.display(path)) }
            guard try attributes(handle: handle) == before else { throw SFTPError.changedFile(SFTPPath.display(path)) }
            didClose = true; try closeHandle(handle)
            let destination = try local.finishChoosingName(cancellation: cancellation) { plan.claims.claim(.local($0), owner: item.components) }
            if item.components.last!.needsConversion { recordNameConversion(source: path, destination: destination) }
            return destination
        }
    }

    private func transferSerially(_ request: SFTPTransferRequest,
                                  progress: @escaping @Sendable (SFTPProgress) -> Void) throws {
        let plan = try prepare(request)
        var bytes: UInt64 = 0, files = 0
        var destinationPath = plan.destinationPath
        var lastUpdate: TimeInterval = 0
        func report(_ path: String, force: Bool = false) {
            let now = ProcessInfo.processInfo.systemUptime
            guard force || now - lastUpdate >= 0.1 else { return }; lastUpdate = now
            progress(SFTPProgress(completedBytes: bytes, totalBytes: plan.totalBytes, currentPath: path,
                                  completedFiles: files, totalFiles: plan.files.count, destinationPath: destinationPath))
        }
        report(request.description, force: true)
        for item in plan.files {
            let path = try plan.path(item)
            let destination = try transfer(item, in: plan) { count in bytes += count; report(path.display) }
            if !plan.isDirectory { destinationPath = destination }
            files += 1; report(destination, force: true)
        }
    }
    public func upload(_ source: URL, to remoteDirectory: SFTPRemotePath,
                       progress: @escaping @Sendable (SFTPProgress) -> Void = { _ in }) throws {
        try transferSerially(.upload(source, remoteDirectory), progress: progress)
    }
    public func download(_ source: SFTPRemotePath, to localDirectory: URL,
                         progress: @escaping @Sendable (SFTPProgress) -> Void = { _ in }) throws {
        try transferSerially(.download(source, localDirectory), progress: progress)
    }
}

extension SFTPClient {
    public func upload(_ source: URL, to remoteDirectory: String, progress: @escaping @Sendable (SFTPProgress) -> Void = { _ in }) throws {
        try upload(source, to: SFTPRemotePath(remoteDirectory), progress: progress)
    }
    public func download(_ source: String, to localDirectory: URL, progress: @escaping @Sendable (SFTPProgress) -> Void = { _ in }) throws {
        try download(SFTPRemotePath(source), to: localDirectory, progress: progress)
    }
}
