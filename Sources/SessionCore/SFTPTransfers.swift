import Foundation

private struct SFTPTransferItem {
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
private final class SFTPProgressReporter {
    let plan: SFTPTransferPlan
    let handler: @Sendable (SFTPProgress) -> Void
    var bytes: UInt64 = 0
    var files = 0
    private var lastUpdate: TimeInterval = 0
    init(plan: SFTPTransferPlan, handler: @escaping @Sendable (SFTPProgress) -> Void) { self.plan = plan; self.handler = handler }
    func report(_ path: String, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastUpdate >= 0.1 else { return }; lastUpdate = now
        handler(SFTPProgress(completedBytes: bytes, totalBytes: plan.totalBytes, currentPath: path,
                             completedFiles: files, totalFiles: plan.totalFiles))
    }
}

extension SFTPClient {
    private func remotePath(_ base: String, _ components: [String]) throws -> String {
        try components.reduce(base) { try SFTPPath.join($0, $1) }
    }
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

    /// Stream ordinary files and directory trees. Existing targets are never merged or overwritten.
    /// Unsupported entries fail preflight before writing; bounds keep recursion and memory finite.
    public func upload(_ source: URL, to remoteDirectory: String,
                       progress: @escaping @Sendable (SFTPProgress) -> Void = { _ in }) throws {
        try cancellation.check()
        guard source.isFileURL else { throw SFTPError.invalidPath }
        let name = source.lastPathComponent; try SFTPPath.validateName(name)
        let parent = try SFTPLocalDirectory(url: source.deletingLastPathComponent())
        let destination = try realPath(remoteDirectory)
        try requireAbsent(SFTPPath.join(destination, name))
        let plan = try localPlan(parent: parent, name: name)
        let reporter = SFTPProgressReporter(plan: plan, handler: progress)
        reporter.report(source.path, force: true)
        for item in plan.items {
            try cancellation.check()
            let path = try remotePath(destination, item.components)
            if item.attributes.kind == .directory { try makeDirectory(path); continue }
            let directory = try parent.walk(Array(item.components.dropLast()))
            let local = try directory.openFile(item.components.last!)
            guard local.size == item.attributes.size else { throw SFTPError.changedFile(SFTPPath.display(path)) }
            let remoteParent = try remotePath(destination, Array(item.components.dropLast()))
            let temporary = try SFTPPath.join(remoteParent, ".docklark-\(UUID().uuidString).part")
            var handle: Data?
            var created = false
            do {
                try requireAbsent(path)
                handle = try createFile(temporary); created = true
                var offset: UInt64 = 0
                while offset < local.size {
                    try cancellation.check()
                    let count = Int(min(UInt64(SFTPWire.blockSize), local.size - offset))
                    let data = try local.read(offset: offset, count: count)
                    try write(handle!, offset: offset, data: data)
                    offset += UInt64(data.count); reporter.bytes += UInt64(data.count); reporter.report(path)
                }
                try local.checkUnchanged()
                let current = handle!; handle = nil; try closeHandle(current)
                try cancellation.check(); try rename(temporary, to: path)
                reporter.files += 1; reporter.report(path, force: true)
            } catch {
                if let handle { try? closeHandle(handle) }
                // A cancelled/dead channel may leave this uniquely named staging file remotely.
                // Do not open another connection, delete final paths, or pretend cleanup succeeded.
                if created { try? remove(temporary, isDirectory: false) }
                throw error
            }
        }
    }
    public func download(_ source: String, to localDirectory: URL,
                         progress: @escaping @Sendable (SFTPProgress) -> Void = { _ in }) throws {
        try cancellation.check(); try SFTPPath.validate(source)
        guard source.hasPrefix("/"), let component = source.split(separator: "/").last else { throw SFTPError.invalidPath }
        let name = String(component); try SFTPPath.validateName(name)
        let parent = try SFTPLocalDirectory(url: localDirectory)
        try parent.requireAbsent(name)
        let plan = try remotePlan(source, name: name)
        let sourceParent = SFTPPath.parent(source)
        let reporter = SFTPProgressReporter(plan: plan, handler: progress)
        reporter.report(source, force: true)
        for item in plan.items {
            try cancellation.check()
            let directory = try parent.walk(Array(item.components.dropLast()))
            let name = item.components.last!
            if item.attributes.kind == .directory { _ = try directory.makeDirectory(name); continue }
            let path = try remotePath(sourceParent, item.components)
            // Re-check both pathname and opened handle: do not intentionally follow a link.
            guard try attributes(path).kind == .file else { throw SFTPError.unsupportedFile(SFTPPath.display(path)) }
            let handle = try openRead(path)
            var closed = false
            defer { if !closed { try? closeHandle(handle) } }
            let before = try attributes(handle: handle)
            guard before.kind == .file, let size = before.size, size == item.attributes.size else {
                throw SFTPError.changedFile(SFTPPath.display(path))
            }
            let local = try SFTPLocalDownload(directory: directory, name: name)
            var offset: UInt64 = 0
            while offset < size {
                let count = Int(min(UInt64(SFTPWire.blockSize), size - offset))
                let data: Data
                do { data = try read(handle, offset: offset, count: count) }
                catch SFTPError.remote(1, _) { throw SFTPError.changedFile(SFTPPath.display(path)) }
                try local.write(data)
                offset += UInt64(data.count); reporter.bytes += UInt64(data.count); reporter.report(path)
            }
            guard try attributes(handle: handle) == before else { throw SFTPError.changedFile(SFTPPath.display(path)) }
            closed = true; try closeHandle(handle)
            try cancellation.check(); try local.finish()
            reporter.files += 1; reporter.report(path, force: true)
        }
    }
}
