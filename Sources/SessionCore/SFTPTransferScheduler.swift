import Foundation

public struct SFTPTransferActivity: Sendable {
    public let activeFiles: Int
    public let preparing: Int
    public let limit: Int
    public let requestedLimit: Int
    public init(activeFiles: Int = 0, preparing: Int = 0, limit: Int = 3, requestedLimit: Int = 3) {
        self.activeFiles = activeFiles; self.preparing = preparing
        self.limit = limit; self.requestedLimit = requestedLimit
    }
}
public enum SFTPTransferEvent: Sendable {
    case started(UUID)
    case progress(UUID, SFTPProgress)
    case finished(UUID, Result<Void, SFTPError>)
    case activity(SFTPTransferActivity)
    case cleanupWarning(UUID, SFTPTemporaryFileIssue)
}

private struct SFTPPathAccess {
    let remote: Bool
    let path: String
    let writes: Bool
    func conflicts(_ other: Self) -> Bool {
        guard remote == other.remote, writes || other.writes else { return false }
        return path == other.path || path == "/" || other.path == "/" ||
            path.hasPrefix(other.path + "/") || other.path.hasPrefix(path + "/")
    }
}
private extension SFTPTransferRequest {
    var accesses: [SFTPPathAccess] {
        func remotePath(_ value: String) -> String {
            // Relative SFTP destinations cannot be resolved until REALPATH. Reserve
            // the whole remote namespace conservatively in that compatibility case.
            value.hasPrefix("/") ? URL(fileURLWithPath: value).standardizedFileURL.path : "/"
        }
        switch self {
        case .upload(let source, let target):
            let destination = target.hasPrefix("/") ? ((target as NSString).appendingPathComponent(source.lastPathComponent)) : "/"
            return [.init(remote: false, path: source.standardizedFileURL.path, writes: false),
                    .init(remote: true, path: remotePath(destination), writes: true)]
        case .download(let source, let target):
            return [.init(remote: true, path: remotePath(source), writes: false),
                    .init(remote: false, path: target.appendingPathComponent(name).standardizedFileURL.path, writes: true)]
        }
    }
}

/// Mutable state is protected by lock. Every client and its token are confined to a
/// dedicated serial worker queue; callbacks are delivered in order on eventQueue.
/// No blocking SSH or filesystem operation runs while holding the scheduler lock.
public final class SFTPTransferScheduler: @unchecked Sendable {
    private final class Group: @unchecked Sendable {
        enum Stage { case waiting, preparing, ready, stopping }
        let id: UUID
        let request: SFTPTransferRequest
        let userToken: SFTPCancellation
        let stop = SFTPCancellation()
        var accesses: [SFTPPathAccess]
        var stage = Stage.waiting
        var plan: SFTPPreparedTransfer?
        var nextFile = 0
        var retries: [Int] = []
        var inFlight = 0
        var bytes: UInt64 = 0
        var files = 0
        var path = ""
        var destinationPath: String?
        var lastProgress: TimeInterval = 0
        var failure: SFTPError?
        init(id: UUID, request: SFTPTransferRequest, cancellation: SFTPCancellation) {
            self.id = id; self.request = request; userToken = cancellation; accesses = request.accesses
            stop.follow(cancellation)
        }
    }
    private final class Worker: @unchecked Sendable {
        let queue = DispatchQueue(label: "Docklark.SFTP.Worker", qos: .utility)
        let token = SFTPCancellation()
        // These flags belong to the scheduler lock; client belongs only to queue.
        var busy = false
        var ready = false
        var disabled = false
        var client: SFTPClient?
        func close() { client?.close(); client = nil }
    }
    private struct Work: Sendable {
        let group: Group
        let file: Int?
        let plan: SFTPPreparedTransfer?
    }
    private enum Output { case prepared(SFTPPreparedTransfer), transferred(String) }
    private let lock = NSLock()
    private let eventQueue = DispatchQueue(label: "Docklark.SFTP.Events")
    private let factory: @Sendable (SFTPCancellation) throws -> SFTPClient
    private let handler: @Sendable (SFTPTransferEvent) -> Void
    private var groups: [Group] = []
    private var workers: [Worker] = []
    private var cursor = 0
    private var requestedLimit: Int
    private var channelLimit: Int?
    private var closed = false
    private var closingWorkers = 0
    private var pendingFinishes: [SFTPTransferEvent] = []

    public convenience init(endpoint: SFTPEndpoint, maxConcurrentFiles: Int = 3,
                            onEvent: @escaping @Sendable (SFTPTransferEvent) -> Void) {
        self.init(maxConcurrentFiles: maxConcurrentFiles, factory: { try SFTPClient(endpoint: endpoint, cancellation: $0) }, onEvent: onEvent)
    }
    init(maxConcurrentFiles: Int = 3, factory: @escaping @Sendable (SFTPCancellation) throws -> SFTPClient,
         onEvent: @escaping @Sendable (SFTPTransferEvent) -> Void) {
        requestedLimit = max(1, min(5, maxConcurrentFiles)); self.factory = factory; handler = onEvent
    }
    deinit {
        for worker in workers {
            worker.token.cancel()
            worker.queue.async { worker.close() }
        }
    }
    public func enqueue(id: UUID, request: SFTPTransferRequest, cancellation: SFTPCancellation) {
        lock.withLock {
            guard !closed, !groups.contains(where: { $0.id == id }) else { return }
            groups.append(Group(id: id, request: request, cancellation: cancellation))
        }
        advance()
    }
    public func setConcurrency(_ count: Int) {
        lock.withLock {
            requestedLimit = max(1, min(5, count)); channelLimit = nil
            workers.forEach { $0.disabled = false }
        }
        advance()
    }
    public func cancel(_ id: UUID) {
        lock.withLock { groups.first(where: { $0.id == id })?.userToken.cancel() }
        advance()
    }
    public func shutdown() {
        RuntimeLog.shared.debug("sftp", "queue_shutdown", fields: diagnosticFields())
        let current = lock.withLock {
            closed = true; groups.forEach { $0.userToken.cancel(); $0.stop.cancel() }
            return workers
        }
        for worker in current {
            worker.token.cancel(); worker.queue.async { worker.close() }
        }
        advance()
    }
    func diagnosticFields() -> [String: String] {
        lock.withLock {
            ["groups": String(groups.count), "closing_workers": String(closingWorkers),
             "pending_completions": String(pendingFinishes.count), "limit": String(limit),
             "workers": workers.map { "\($0.busy ? 1 : 0)/\($0.ready ? 1 : 0)/\($0.disabled ? 1 : 0)" }.joined(separator: ","),
             "jobs": groups.map { "\($0.id):\($0.stage):\($0.inFlight):\($0.nextFile)/\($0.plan?.files.count ?? -1):\($0.retries.count)" }.joined(separator: ",")]
        }
    }
    private var limit: Int { min(requestedLimit, channelLimit ?? requestedLimit) }
    private func publish(_ event: SFTPTransferEvent) {
        eventQueue.async { [handler] in handler(event) }
    }
    private func report(_ group: Group, force: Bool = false) {
        guard let plan = group.plan else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - group.lastProgress >= 0.1 else { return }; group.lastProgress = now
        publish(.progress(group.id, SFTPProgress(completedBytes: group.bytes, totalBytes: plan.totalBytes,
            currentPath: group.path, completedFiles: group.files, totalFiles: plan.files.count,
            destinationPath: group.destinationPath)))
    }
    private func reserveDestination(_ path: String, for group: Group) -> Bool {
        lock.withLock {
            guard !closed, let index = groups.firstIndex(where: { $0 === group }) else { return false }
            let remote: Bool
            switch group.request { case .upload: remote = true; case .download: remote = false }
            let access = SFTPPathAccess(remote: remote, path: URL(fileURLWithPath: path).standardizedFileURL.path, writes: true)
            for (otherIndex, other) in groups.enumerated() where other !== group && (otherIndex < index || other.stage != .waiting) {
                if other.accesses.contains(where: { $0.conflicts(access) }) { return false }
            }
            // Reserving a directory already protects every descendant in that plan.
            if !group.accesses.contains(where: { $0.remote == remote && $0.writes &&
                ($0.path == access.path || access.path.hasPrefix($0.path + "/")) }) {
                group.accesses.append(access)
            }
            return true
        }
    }
    private func finishSettledGroups() {
        groups.removeAll { group in
            if group.userToken.isCancelled || group.failure != nil { group.stop.cancel(); group.stage = .stopping }
            guard group.inFlight == 0 else { return false }
            let finished = group.stage == .stopping ||
                (group.stage == .ready && group.retries.isEmpty && group.nextFile == group.plan?.files.count)
            guard finished else { return false }
            report(group, force: true)
            let result: Result<Void, SFTPError>
            if let failure = group.failure { result = .failure(failure) }
            else if group.userToken.isCancelled { result = .failure(.cancelled) }
            else { result = .success(()) }
            pendingFinishes.append(.finished(group.id, result))
            RuntimeLog.shared.record(.info, "sftp", "queue_job_finished", fields: ["job": group.id.uuidString,
                "direction": group.request.diagnosticKind, "files": String(group.files), "bytes": String(group.bytes)])
            return true
        }
    }
    private func nextWork() -> Work? {
        guard !groups.isEmpty else { return nil }
        for step in 0..<groups.count {
            let index = (cursor + step) % groups.count, group = groups[index]
            guard !group.stop.isCancelled else { continue }
            let work: Work
            switch group.stage {
            case .waiting:
                let blocked = groups[..<index].contains { earlier in
                    earlier.accesses.contains { a in group.accesses.contains { a.conflicts($0) } }
                }
                guard !blocked else { continue }
                group.stage = .preparing; work = Work(group: group, file: nil, plan: nil)
                publish(.started(group.id))
            case .ready:
                guard let plan = group.plan else { continue }
                let file: Int
                if !group.retries.isEmpty { file = group.retries.removeFirst() }
                else {
                    guard group.nextFile < plan.files.count else { continue }
                    file = group.nextFile; group.nextFile += 1
                }
                work = Work(group: group, file: file, plan: plan)
            case .preparing, .stopping: continue
            }
            group.inFlight += 1; cursor = (index + 1) % groups.count
            return work
        }
        return nil
    }
    private func advance() {
        var assignments: [(Worker, Work)] = []
        var retiring: [Worker] = []
        lock.withLock {
            finishSettledGroups()
            if groups.isEmpty {
                // Reuse channels within a queue, then release them before reporting
                // its last completion so listings/monitoring can use MaxSessions.
                for worker in workers where !worker.busy && worker.ready {
                    worker.busy = true; worker.ready = false; closingWorkers += 1; retiring.append(worker)
                }
            }
            if closingWorkers == 0 {
                pendingFinishes.forEach(publish); pendingFinishes.removeAll()
            }
            if !closed {
                // Confirm one working subsystem before trying additional channels. This
                // distinguishes a missing SFTP subsystem from a per-connection channel cap.
                let ready = workers.filter { $0.ready }.count
                let capacity = ready == 0 ? 1 : limit
                while workers.filter({ $0.busy }).count < capacity {
                    guard let work = nextWork() else { break }
                    let worker: Worker
                    if let idle = workers.first(where: { !$0.busy && !$0.disabled && $0.ready }) ??
                        workers.first(where: { !$0.busy && !$0.disabled }) { worker = idle }
                    else { worker = Worker(); workers.append(worker) }
                    worker.busy = true; assignments.append((worker, work))
                }
            }
            let preparing = groups.filter { $0.stage == .preparing }.count
            let occupied = groups.reduce(0) { $0 + $1.inFlight }
            publish(.activity(.init(activeFiles: max(0, occupied - preparing), preparing: preparing,
                                    limit: limit, requestedLimit: requestedLimit)))
        }
        for (worker, work) in assignments {
            worker.queue.async { [self] in execute(work, on: worker) }
        }
        for worker in retiring {
            worker.queue.async { [self] in
                worker.close()
                lock.withLock { worker.busy = false; closingWorkers -= 1 }
                advance()
            }
        }
    }
    private func execute(_ work: Work, on worker: Worker) {
        worker.token.follow(work.group.stop)
        var startupFailure = false
        let result: Result<Output, SFTPError>
        do {
            try worker.token.check()
            if worker.client == nil {
                do { worker.client = try factory(worker.token) }
                catch { startupFailure = true; throw error }
                lock.withLock { worker.ready = true }; advance()
            }
            guard let client = worker.client else { throw SFTPError.invalidTarget }
            client.onCleanupIssue = { [weak self] issue in self?.publish(.cleanupWarning(work.group.id, issue)) }
            if let file = work.file, let plan = work.plan {
                let item = plan.files[file], path = try plan.path(item)
                let destination = try client.transfer(item, in: plan) { count in
                    self.lock.withLock {
                        work.group.bytes += count; work.group.path = path; self.report(work.group)
                    }
                }
                result = .success(.transferred(destination))
            } else {
                let group = work.group
                result = .success(.prepared(try client.prepare(group.request) { [weak self, weak group] path in
                    guard let self, let group else { return false }
                    return self.reserveDestination(path, for: group)
                }))
            }
        } catch {
            let error = (error as? SFTPError) ?? .local(SFTPPath.display(error.localizedDescription))
            result = .failure(error); worker.close()
        }
        worker.token.follow(nil)
        let reusable = worker.client != nil && worker.client?.closed == false
        lock.withLock {
            worker.busy = false; worker.ready = reusable
            let group = work.group; group.inFlight -= 1
            if startupFailure, !group.stop.isCancelled, workers.contains(where: { $0 !== worker && $0.ready }) {
                channelLimit = max(1, workers.filter { $0.ready }.count); worker.disabled = true
                if let file = work.file { group.retries.append(file) } else { group.stage = .waiting }
                RuntimeLog.shared.record(.warning, "sftp", "concurrency_reduced", fields: ["limit": String(limit), "requested": String(requestedLimit)])
            } else {
                switch result {
                case .success(.prepared(let plan)):
                    group.plan = plan; group.stage = .ready; group.path = group.request.description
                    group.destinationPath = plan.destinationPath; report(group, force: true)
                case .success(.transferred(let path)):
                    group.files += 1; group.path = path
                    if group.plan?.isDirectory == false { group.destinationPath = path }
                    report(group, force: true)
                case .failure(let error):
                    if group.failure == nil, !group.userToken.isCancelled { group.failure = error }
                    group.stage = .stopping; group.stop.cancel()
                }
            }
        }
        advance()
    }
}
