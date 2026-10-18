import Foundation
import XCTest
@testable import SessionCore

private final class SchedulerEvidence: @unchecked Sendable {
    let lock = NSLock()
    var results: [UUID: Result<Void, SFTPError>] = [:]
    var activities: [SFTPTransferActivity] = []
    var clients = 0
    func opened() -> Int { lock.withLock { clients += 1; return clients } }
}
private final class TransferGate: @unchecked Sendable {
    let condition = NSCondition()
    let target: Int
    var active = 0
    var maximum = 0
    var opened = false
    var onOpen: (@Sendable () -> Void)?
    init(_ target: Int) { self.target = target }
    func enter(_ token: SFTPCancellation) throws {
        condition.lock(); active += 1; maximum = max(maximum, active)
        var callback: (@Sendable () -> Void)?
        if active >= target && !opened { opened = true; callback = onOpen; condition.broadcast() }
        let deadline = Date().addingTimeInterval(3)
        while !opened && !token.isCancelled && Date() < deadline { condition.wait(until: Date().addingTimeInterval(0.02)) }
        condition.unlock(); callback?()
        Thread.sleep(forTimeInterval: 0.015)
        if token.isCancelled { leave(); throw SFTPError.cancelled }
    }
    func leave() { condition.lock(); active -= 1; condition.unlock() }
}
private final class ObservedSFTPTransport: SFTPTransport {
    let peer: SFTPTestServer
    let gate: TransferGate
    let token: SFTPCancellation
    init(store: SFTPTestServer.Store, gate: TransferGate, token: SFTPCancellation) {
        peer = SFTPTestServer(store: store); self.gate = gate; self.token = token
    }
    func send(_ payload: Data) throws {
        if payload.first == 5 || payload.first == 6 {
            try gate.enter(token); defer { gate.leave() }; try peer.send(payload)
        } else { try peer.send(payload) }
    }
    func receive() throws -> Data { try token.check(); return try peer.receive() }
    func close() { peer.close() }
}

final class SFTPTransferSchedulerTests: XCTestCase {
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }; return root
    }
    private func folder(_ root: URL, name: String, count: Int) throws -> URL {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("空目录"), withIntermediateDirectories: true)
        for index in 0..<count {
            try Data(repeating: UInt8(index), count: 1024).write(to: directory.appendingPathComponent(index == 0 ? ".隐藏" : "file\(index)"))
        }
        return directory
    }
    private func scheduler(store: SFTPTestServer.Store, gate: TransferGate, evidence: SchedulerEvidence,
                           limit: Int, completed: XCTestExpectation, denyAdditional: Bool = false) -> SFTPTransferScheduler {
        SFTPTransferScheduler(maxConcurrentFiles: limit, factory: { token in
            let opened = evidence.opened()
            if denyAdditional && opened > 1 { throw SFTPError.unavailable("channel limit") }
            return try SFTPClient(transport: ObservedSFTPTransport(store: store, gate: gate, token: token), cancellation: token)
        }, onEvent: { event in
            switch event {
            case .finished(let id, let result):
                evidence.lock.withLock { evidence.results[id] = result }; completed.fulfill()
            case .activity(let value): evidence.lock.withLock { evidence.activities.append(value) }
            default: break
            }
        })
    }
    func testFolderFilesShareThreeSlotsAndReuseChannels() throws {
        let source = try folder(temporary(), name: "目录", count: 9)
        let store = SFTPTestServer.Store(), gate = TransferGate(3), evidence = SchedulerEvidence()
        let done = expectation(description: "folder complete")
        let scheduler = scheduler(store: store, gate: gate, evidence: evidence, limit: 3, completed: done)
        defer { scheduler.shutdown() }
        let id = UUID(); scheduler.enqueue(id: id, request: .upload(source, "/home"), cancellation: SFTPCancellation())
        wait(for: [done], timeout: 8)
        try evidence.lock.withLock { try evidence.results[id]?.get(); XCTAssertEqual(evidence.clients, 3) }
        XCTAssertEqual(gate.maximum, 3)
        let nodes = SFTPTestServer(store: store).nodes
        XCTAssertEqual(nodes["/home/目录/空目录"]?.attributes.kind, .directory)
        for index in 0..<9 {
            XCTAssertEqual(nodes["/home/目录/" + (index == 0 ? ".隐藏" : "file\(index)")]?.data, Data(repeating: UInt8(index), count: 1024))
        }
    }
    func testConcurrentCollidingFilesReserveDistinctDestinations() throws {
        let sourceRoot = try temporary(), source = sourceRoot.appendingPathComponent("a.zip")
        let named = sourceRoot.appendingPathComponent("a(1).zip")
        try Data([1, 2, 3]).write(to: source); try Data([4, 5, 6]).write(to: named)
        let store = SFTPTestServer.Store(), gate = TransferGate(1), evidence = SchedulerEvidence()
        store.lock.withLock { store.nodes["/home/a.zip"] = .init(data: Data([9])) }
        let done = expectation(description: "all copies complete"); done.expectedFulfillmentCount = 3
        let scheduler = scheduler(store: store, gate: gate, evidence: evidence, limit: 3, completed: done)
        defer { scheduler.shutdown() }
        for file in [source, named, source] {
            scheduler.enqueue(id: UUID(), request: .upload(file, "/home"), cancellation: SFTPCancellation())
        }
        wait(for: [done], timeout: 8)
        try evidence.lock.withLock { for result in evidence.results.values { try result.get() } }
        let nodes = SFTPTestServer(store: store).nodes
        XCTAssertEqual(nodes["/home/a.zip"]?.data, Data([9]))
        let copies = (1...3).compactMap { nodes["/home/a(\($0)).zip"]?.data }
        XCTAssertEqual(copies.count, 3)
        XCTAssertEqual(copies.filter { $0 == Data([1, 2, 3]) }.count, 2)
        XCTAssertEqual(copies.filter { $0 == Data([4, 5, 6]) }.count, 1)
        XCTAssertFalse(nodes.keys.contains { $0.hasSuffix(".part") })
    }
    func testConfiguredFiveSlotsAreSharedAcrossQueueItemsAndFolders() throws {
        let root = try temporary(), source = try folder(root, name: "tree", count: 8)
        let single = root.appendingPathComponent("single"); try Data([1, 2, 3]).write(to: single)
        let store = SFTPTestServer.Store(), gate = TransferGate(5), evidence = SchedulerEvidence()
        let done = expectation(description: "two jobs complete"); done.expectedFulfillmentCount = 2
        let scheduler = scheduler(store: store, gate: gate, evidence: evidence, limit: 5, completed: done)
        defer { scheduler.shutdown() }
        scheduler.enqueue(id: UUID(), request: .upload(source, "/home"), cancellation: SFTPCancellation())
        scheduler.enqueue(id: UUID(), request: .upload(single, "/home"), cancellation: SFTPCancellation())
        wait(for: [done], timeout: 8)
        XCTAssertEqual(gate.maximum, 5)
        try evidence.lock.withLock {
            XCTAssertLessThanOrEqual(evidence.clients, 5)
            for result in evidence.results.values { try result.get() }
        }
    }
    func testAdditionalChannelRefusalFallsBackToOneWithoutFailingFiles() throws {
        let source = try folder(temporary(), name: "tree", count: 5)
        let store = SFTPTestServer.Store(), gate = TransferGate(1), evidence = SchedulerEvidence()
        let done = expectation(description: "degraded folder complete")
        let scheduler = scheduler(store: store, gate: gate, evidence: evidence, limit: 3, completed: done, denyAdditional: true)
        defer { scheduler.shutdown() }
        let id = UUID(); scheduler.enqueue(id: id, request: .upload(source, "/home"), cancellation: SFTPCancellation())
        wait(for: [done], timeout: 8)
        try evidence.lock.withLock {
            try evidence.results[id]?.get()
            XCTAssertTrue(evidence.activities.contains { $0.limit == 1 && $0.requestedLimit == 3 })
            XCTAssertLessThanOrEqual(evidence.clients, 3)
        }
        XCTAssertEqual(gate.maximum, 1)
    }
    func testOverlappingUploadAndDownloadWaitForWholeFolderAndPreserveBytes() throws {
        let root = try temporary(), output = try temporary(), source = try folder(root, name: "tree", count: 6)
        let store = SFTPTestServer.Store(), gate = TransferGate(3), evidence = SchedulerEvidence()
        let done = expectation(description: "dependent jobs complete"); done.expectedFulfillmentCount = 2
        let scheduler = scheduler(store: store, gate: gate, evidence: evidence, limit: 3, completed: done)
        defer { scheduler.shutdown() }
        scheduler.enqueue(id: UUID(), request: .upload(source, "/home"), cancellation: SFTPCancellation())
        scheduler.enqueue(id: UUID(), request: .download("/home/tree", output), cancellation: SFTPCancellation())
        wait(for: [done], timeout: 8)
        try evidence.lock.withLock { for result in evidence.results.values { try result.get() } }
        XCTAssertLessThanOrEqual(gate.maximum, 3)
        for index in 0..<6 {
            let name = index == 0 ? ".隐藏" : "file\(index)"
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("tree/" + name)), try Data(contentsOf: source.appendingPathComponent(name)))
        }
    }
    func testCancellingFolderStopsItsWorkersAndOtherJobCompletes() throws {
        let root = try temporary(), source = try folder(root, name: "cancelled", count: 9)
        let single = root.appendingPathComponent("safe"); try Data([4, 5, 6]).write(to: single)
        let store = SFTPTestServer.Store(), gate = TransferGate(3), evidence = SchedulerEvidence(), token = SFTPCancellation()
        gate.onOpen = { token.cancel() }
        let done = expectation(description: "cancel settles and other job completes"); done.expectedFulfillmentCount = 2
        let scheduler = scheduler(store: store, gate: gate, evidence: evidence, limit: 3, completed: done)
        defer { scheduler.shutdown() }
        let cancelled = UUID(), safe = UUID()
        scheduler.enqueue(id: cancelled, request: .upload(source, "/home"), cancellation: token)
        scheduler.enqueue(id: safe, request: .upload(single, "/home"), cancellation: SFTPCancellation())
        wait(for: [done], timeout: 8)
        try evidence.lock.withLock {
            XCTAssertThrowsError(try evidence.results[cancelled]?.get()) { XCTAssertEqual($0 as? SFTPError, .cancelled) }
            try evidence.results[safe]?.get()
        }
        XCTAssertEqual(store.lock.withLock { store.nodes["/home/safe"]?.data }, Data([4, 5, 6]))
        XCTAssertEqual(gate.active, 0)
    }
    func testFirstChannelFailureFailsOnceWithoutRetryingAuthentication() throws {
        let evidence = SchedulerEvidence(), done = expectation(description: "first channel fails")
        let scheduler = SFTPTransferScheduler(factory: { _ in
            _ = evidence.opened(); throw SFTPError.unavailable("subsystem unavailable")
        }, onEvent: { event in if case .finished = event { done.fulfill() } })
        defer { scheduler.shutdown() }
        scheduler.enqueue(id: UUID(), request: .upload(URL(fileURLWithPath: "/tmp/a"), "/home"), cancellation: SFTPCancellation())
        wait(for: [done], timeout: 3)
        XCTAssertEqual(evidence.lock.withLock { evidence.clients }, 1)
    }
    func testDirectoryWriteErrorStopsItsSiblingsAndUnrelatedJobCompletes() throws {
        let root = try temporary(), bad = try folder(root, name: "bad", count: 9)
        let safe = root.appendingPathComponent("safe"); try Data([7, 8, 9]).write(to: safe)
        let store = SFTPTestServer.Store(), gate = TransferGate(3), evidence = SchedulerEvidence()
        let done = expectation(description: "failure settles and safe file completes"); done.expectedFulfillmentCount = 2
        let scheduler = SFTPTransferScheduler(maxConcurrentFiles: 3, factory: { token in
            let transport = ObservedSFTPTransport(store: store, gate: gate, token: token)
            transport.peer.before = { [weak peer = transport.peer] type in
                if type == 6, let peer, peer.handles.values.contains(where: { SFTPRemotePath("/home/bad").contains($0.path) }) {
                    peer.failWriteAt = peer.writeCount + 1
                }
            }
            return try SFTPClient(transport: transport, cancellation: token)
        }, onEvent: { event in
            if case .finished(let id, let result) = event {
                evidence.lock.withLock { evidence.results[id] = result }; done.fulfill()
            }
        })
        defer { scheduler.shutdown() }
        let badID = UUID(), safeID = UUID()
        scheduler.enqueue(id: badID, request: .upload(bad, "/home"), cancellation: SFTPCancellation())
        scheduler.enqueue(id: safeID, request: .upload(safe, "/home"), cancellation: SFTPCancellation())
        wait(for: [done], timeout: 8)
        try evidence.lock.withLock {
            XCTAssertThrowsError(try evidence.results[badID]?.get()) {
                guard case .remote = $0 as? SFTPError else { return XCTFail("Expected original write error") }
            }
            try evidence.results[safeID]?.get()
        }
        XCTAssertEqual(gate.active, 0)
        XCTAssertEqual(store.lock.withLock { store.nodes["/home/safe"]?.data }, Data([7, 8, 9]))
    }
}
