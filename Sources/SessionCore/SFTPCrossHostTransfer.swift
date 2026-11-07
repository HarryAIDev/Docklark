import Foundation

public enum SFTPCrossHostTransfer {
    private struct Item {
        let path: SFTPRemotePath
        let components: [SFTPName]
        let attributes: SFTPAttributes
        let children: [SFTPName]
    }
    /// Relay bounded blocks between two authenticated channels. Each channel belongs
    /// to this worker. A private destination tree is published with no-replace rename.
    @discardableResult
    public static func copy(source: SFTPClient, destination: SFTPClient, path: SFTPRemotePath,
                            to directory: SFTPRemotePath, cancellation: SFTPCancellation,
                            progress: (SFTPProgress) -> Void = { _ in }) throws -> SFTPRemotePath {
        guard path.isAbsolute, let name = path.lastName else { throw SFTPError.invalidPath }
        let targetDirectory = try destination.realPath(directory)
        var plan: [Item] = [], total: UInt64 = 0
        func visit(_ path: SFTPRemotePath, components: [SFTPName]) throws {
            try cancellation.check()
            guard plan.count < SFTPWire.maximumEntries, components.count <= SFTPWire.maximumDepth else { throw SFTPError.limit }
            let attributes = try source.attributes(path)
            guard attributes.kind == .file || attributes.kind == .directory else { throw SFTPError.unsupportedFile(path.display) }
            let entries = attributes.kind == .directory ? try source.listDirectory(path).entries : []
            plan.append(Item(path: path, components: components, attributes: attributes, children: entries.map(\.rawName)))
            if attributes.kind == .file {
                guard let size = attributes.size else { throw SFTPError.invalidPacket }
                let sum = total.addingReportingOverflow(size); guard !sum.overflow else { throw SFTPError.limit }; total = sum.partialValue
            }
            for entry in entries { try visit(path.appending(entry.rawName), components: components + [entry.rawName]) }
        }
        try visit(path, components: [])
        let isDirectory = plan[0].attributes.kind == .directory
        let staging = try targetDirectory.appending(SFTPName(".docklark-relay-" + UUID().uuidString + ".part"))
        var created: [(SFTPRemotePath, Bool)] = [], bytes: UInt64 = 0, files = 0
        let fileCount = plan.filter { $0.attributes.kind == .file }.count
        func target(_ item: Item) throws -> SFTPRemotePath { try item.components.reduce(staging) { try $0.appending($1) } }
        var lastReport: TimeInterval = 0
        func publishProgress(_ current: String, destinationPath: String? = nil, force: Bool = false) {
            let now = ProcessInfo.processInfo.systemUptime
            guard force || now - lastReport >= 0.1 else { return }; lastReport = now
            progress(.init(completedBytes: bytes, totalBytes: total, currentPath: current, completedFiles: files, totalFiles: fileCount, destinationPath: destinationPath))
        }
        publishProgress(path.display, force: true)
        do {
            for item in plan {
                try cancellation.check()
                let output = try target(item)
                if item.attributes.kind == .directory {
                    try destination.makeDirectory(output); created.append((output, true)); continue
                }
                let input = try source.openRead(item.path)
                defer { try? source.closeHandle(input) }
                guard try source.attributes(handle: input) == item.attributes else { throw SFTPError.changedFile(item.path.display) }
                let handle = try destination.createFile(output)
                created.append((output, false))
                var closed = false
                defer { if !closed { try? destination.closeHandle(handle) } }
                let size = item.attributes.size!
                try source.relayContents(input, size: size, destination: destination, output: handle) { count in
                    bytes += count; publishProgress(item.path.display)
                }
                guard try source.attributes(handle: input) == item.attributes,
                      try source.attributes(item.path) == item.attributes,
                      try destination.attributes(handle: handle).size == size else { throw SFTPError.changedFile(item.path.display) }
                try destination.closeHandle(handle); closed = true
                try destination.setPermissions(output, permissions: (item.attributes.permissions ?? 0o600) & 0o777)
                files += 1; publishProgress(item.path.display, force: true)
            }
            // Check the entire source again before exposing the new root name.
            for item in plan {
                try cancellation.check()
                guard try source.attributes(item.path) == item.attributes else { throw SFTPError.changedFile(item.path.display) }
                if item.attributes.kind == .directory {
                    let children = try source.listDirectory(item.path).entries.map(\.rawName)
                    guard Set(children) == Set(item.children) else { throw SFTPError.changedFile(item.path.display) }
                }
            }
            for item in plan.reversed() where item.attributes.kind == .directory {
                try destination.setPermissions(target(item), permissions: (item.attributes.permissions ?? 0o700) & 0o777)
            }
            for attempt in 0..<SFTPWire.maximumEntries {
                try cancellation.check()
                let candidate: SFTPName
                if attempt == 0 { candidate = name }
                else if let utf8 = name.utf8 { candidate = try SFTPName(SFTPCopyName.candidate(utf8, directory: isDirectory, attempt: attempt, converted: true)) }
                else {
                    let suffix = Data("(\(attempt))".utf8)
                    candidate = SFTPName(rawBytes: Data(name.rawBytes.prefix(255 - suffix.count)) + suffix)
                }
                let result = try targetDirectory.appending(candidate)
                do {
                    try destination.rename(staging, to: result)
                    publishProgress(result.display, destinationPath: result.display, force: true)
                    return result
                } catch let error as SFTPError where error.isCollision { continue }
                catch let error as SFTPError {
                    if case .remote(let code, _) = error, code == 4 || code == 11 {
                        do { try destination.requireAbsent(result) }
                        catch SFTPError.collision { continue }
                    }
                    throw error
                }
            }
            throw SFTPError.limit
        } catch {
            let original = error
            if !created.isEmpty {
                do {
                    let token = SFTPCancellation()
                    let deadline = DispatchWorkItem { token.cancel() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: deadline)
                    defer { deadline.cancel() }
                    let cleaner = try destination.cleanupFactory?(token) ?? destination
                    defer { if cleaner !== destination { cleaner.close() } }
                    for (path, directory) in created where directory { try cleaner.setPermissions(path, permissions: 0o700) }
                    for (path, directory) in created.reversed() { try cleaner.remove(path, isDirectory: directory) }
                } catch {
                    throw ConfigurationError(original.localizedDescription + "\n" + L10n.text("terminal_improvements.cleanup_failed", staging.display, error.localizedDescription))
                }
            }
            throw original
        }
    }
}

private extension SFTPError {
    var isCollision: Bool { if case .collision = self { return true }; return false }
}
