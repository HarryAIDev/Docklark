import Foundation
@testable import SessionCore

/// In-memory protocol peer, not a claim of interoperability with a real SSH server.
final class SFTPTestServer: SFTPTransport {
    struct Node {
        var data: Data = Data()
        var mode: UInt32 = 0o100600
        var modified: UInt32 = 1
        var attributes: SFTPAttributes { .init(size: UInt64(data.count), permissions: mode, modified: modified) }
    }
    struct Handle { let path: SFTPRemotePath; var listed = false }
    final class Store: @unchecked Sendable {
        let lock = NSRecursiveLock()
        var nodes: [SFTPRemotePath: Node] = ["/": Node(mode: 0o40700), "/home": Node(mode: 0o40700)]
    }
    let store: Store
    init(store: Store = Store()) { self.store = store }
    var nodes: [String: Node] {
        get { store.lock.withLock {
            var result: [String: Node] = [:]
            for (path, node) in store.nodes { if let text = path.utf8 { result[text] = node } }
            return result
        } }
        set { store.lock.withLock {
            store.nodes = store.nodes.filter { $0.key.utf8 == nil }
            for (path, node) in newValue { store.nodes[SFTPRemotePath(path)] = node }
        } }
    }
    var rawNodes: [SFTPRemotePath: Node] {
        get { store.lock.withLock { store.nodes } }
        set { store.lock.withLock { store.nodes = newValue } }
    }
    var handles: [String: Handle] = [:]
    var nextHandle = 0
    private var replies: [Data] = []
    var reverseReplies = false
    private(set) var maximumOutstanding = 0
    var closed = false
    var types: [UInt8] = []
    var atomicRename = false
    var shortRead = false
    var shortReadSize = 7
    var transform: ((Data) -> Data)?
    var before: ((UInt8) throws -> Void)?
    var lastOffset: UInt64?
    var writeCount = 0
    var failWriteAt: Int?
    var onWrite: (() -> Void)?

    static func attributes(_ node: Node) -> Data {
        SFTPWire.uint32(13) + SFTPWire.uint64(UInt64(node.data.count)) + SFTPWire.uint32(node.mode) + SFTPWire.uint32(1) + SFTPWire.uint32(node.modified)
    }
    private func packet(_ type: UInt8, _ id: UInt32, _ data: Data) {
        replies.append(Data([type]) + SFTPWire.uint32(id) + data)
        maximumOutstanding = max(maximumOutstanding, replies.count)
    }
    private func status(_ id: UInt32, _ code: UInt32) { packet(101, id, SFTPWire.uint32(code) + SFTPWire.string("test status") + SFTPWire.string("")) }
    private func name(_ path: SFTPRemotePath, _ id: UInt32) {
        packet(104, id, SFTPWire.uint32(1) + SFTPWire.string(path.rawBytes) + SFTPWire.string("ignored long name") + Self.attributes(rawNodes[path] ?? Node()))
    }
    private func newHandle(_ path: SFTPRemotePath, _ id: UInt32) {
        nextHandle += 1; let token = "h\(nextHandle)"; handles[token] = Handle(path: path)
        packet(102, id, SFTPWire.string(token))
    }
    func send(_ payload: Data) throws {
        var reader = SFTPReader(payload); let type = try reader.byte(); types.append(type)
        try before?(type)
        store.lock.lock(); defer { store.lock.unlock() }
        if type == 1 {
            _ = try reader.uint32()
            var version = Data([2]) + SFTPWire.uint32(3)
            if atomicRename { version += SFTPWire.string("posix-rename@openssh.com") + SFTPWire.string("1") }
            replies.append(version); return
        }
        let id = try reader.uint32()
        switch type {
        case 16:
            let path = SFTPRemotePath(rawBytes: try reader.data()); name(path == "." ? "/home" : path, id)
        case 7:
            let path = SFTPRemotePath(rawBytes: try reader.data())
            if let node = rawNodes[path] { packet(105, id, Self.attributes(node)) } else { status(id, 2) }
        case 8:
            let handle = try reader.string()
            guard let handle = handles[handle], let node = rawNodes[handle.path] else { status(id, 4); return }
            packet(105, id, Self.attributes(node))
        case 11:
            let path = SFTPRemotePath(rawBytes: try reader.data())
            guard rawNodes[path]?.attributes.kind == .directory else { status(id, 2); return }; newHandle(path, id)
        case 12:
            let token = try reader.string()
            guard var handle = handles[token] else { status(id, 4); return }
            if handle.listed { status(id, 1); return }
            handle.listed = true; handles[token] = handle
            let children = rawNodes.keys.filter { $0 != handle.path && $0.parent == handle.path }
                .sorted { $0.rawBytes.lexicographicallyPrecedes($1.rawBytes) }
            var body = SFTPWire.uint32(UInt32(children.count + 2))
            for dot in [".", ".."] { body += SFTPWire.string(dot) + SFTPWire.string("") + Self.attributes(Node(mode: 0o40700)) }
            for path in children { body += SFTPWire.string(path.lastName!.rawBytes) + SFTPWire.string("not an ls parser\n") + Self.attributes(rawNodes[path]!) }
            packet(104, id, body)
        case 3:
            let path = SFTPRemotePath(rawBytes: try reader.data()), flags = try reader.uint32(); _ = try reader.attributes()
            if flags == 0x2A {
                guard rawNodes[path] == nil else { status(id, 4); return }
                rawNodes[path] = Node(); newHandle(path, id)
            } else if flags == 1, rawNodes[path]?.attributes.kind == .file { newHandle(path, id) }
            else { status(id, 2) }
        case 4:
            let token = try reader.string(); handles.removeValue(forKey: token); status(id, 0)
        case 5:
            let token = try reader.string(), offset = try reader.uint64(), count = try reader.uint32(); lastOffset = offset
            guard let handle = handles[token], let data = rawNodes[handle.path]?.data else { status(id, 4); return }
            guard offset < UInt64(data.count) else { status(id, 1); return }
            let length = min(Int(count), shortRead ? shortReadSize : Int(count), data.count - Int(offset))
            packet(103, id, SFTPWire.string(data.subdata(in: Int(offset)..<(Int(offset) + length))))
        case 6:
            let token = try reader.string(), offset = try reader.uint64(), bytes = try reader.data()
            writeCount += 1
            if failWriteAt == writeCount { status(id, 4); return }
            guard let handle = handles[token], var node = rawNodes[handle.path], offset == UInt64(node.data.count) else { status(id, 4); return }
            node.data.append(bytes); rawNodes[handle.path] = node; onWrite?(); status(id, 0)
        case 9:
            let path = SFTPRemotePath(rawBytes: try reader.data()), attributes = try reader.attributes()
            guard var node = rawNodes[path] else { status(id, 2); return }
            if let permissions = attributes.permissions { node.mode = (node.mode & 0xF000) | (permissions & 0o7777) }
            rawNodes[path] = node; status(id, 0)
        case 200:
            let name = try reader.string(), old = SFTPRemotePath(rawBytes: try reader.data()), new = SFTPRemotePath(rawBytes: try reader.data())
            guard atomicRename, name == "posix-rename@openssh.com", rawNodes[old] != nil else { status(id, 8); return }
            renameTree(old, to: new); status(id, 0)
        case 14:
            let path = SFTPRemotePath(rawBytes: try reader.data()); _ = try reader.attributes()
            guard rawNodes[path] == nil else { status(id, 4); return }; rawNodes[path] = Node(mode: 0o40700); status(id, 0)
        case 18:
            let old = SFTPRemotePath(rawBytes: try reader.data()), new = SFTPRemotePath(rawBytes: try reader.data())
            guard rawNodes[old] != nil, rawNodes[new] == nil else { status(id, 4); return }
            renameTree(old, to: new); status(id, 0)
        case 13, 15:
            let path = SFTPRemotePath(rawBytes: try reader.data())
            guard let node = rawNodes[path], type == 15 ? node.attributes.kind == .directory : node.attributes.kind != .directory else { status(id, 4); return }
            guard !rawNodes.keys.contains(where: { $0 != path && path.contains($0) }) else { status(id, 4); return }
            rawNodes.removeValue(forKey: path); status(id, 0)
        default: status(id, 8)
        }
    }
    private func renameTree(_ source: SFTPRemotePath, to destination: SFTPRemotePath) {
        var updated = rawNodes
        let moving = updated.filter { source.contains($0.key) }
        for path in moving.keys { updated.removeValue(forKey: path) }
        for (path, node) in moving {
            let suffix = path.rawBytes.dropFirst(source.rawBytes.count)
            updated[SFTPRemotePath(rawBytes: destination.rawBytes + suffix)] = node
        }
        rawNodes = updated
    }
    func receive() throws -> Data {
        guard !replies.isEmpty else { throw SFTPError.invalidPacket }
        let reply = reverseReplies ? replies.removeLast() : replies.removeFirst()
        return transform?(reply) ?? reply
    }
    func close() { closed = true }
}
