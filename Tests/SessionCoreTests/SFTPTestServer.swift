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
    struct Handle { let path: String; var listed = false }
    final class Store: @unchecked Sendable {
        let lock = NSRecursiveLock()
        var nodes: [String: Node] = ["/": Node(mode: 0o40700), "/home": Node(mode: 0o40700)]
    }
    let store: Store
    init(store: Store = Store()) { self.store = store }
    var nodes: [String: Node] {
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
    private func name(_ path: String, _ id: UInt32) {
        packet(104, id, SFTPWire.uint32(1) + SFTPWire.string(path) + SFTPWire.string("ignored long name") + Self.attributes(nodes[path] ?? Node()))
    }
    private func newHandle(_ path: String, _ id: UInt32) {
        nextHandle += 1; let token = "h\(nextHandle)"; handles[token] = Handle(path: path)
        packet(102, id, SFTPWire.string(token))
    }
    func send(_ payload: Data) throws {
        var reader = SFTPReader(payload); let type = try reader.byte(); types.append(type)
        try before?(type)
        store.lock.lock(); defer { store.lock.unlock() }
        if type == 1 { _ = try reader.uint32(); replies.append(Data([2]) + SFTPWire.uint32(3)); return }
        let id = try reader.uint32()
        switch type {
        case 16:
            let path = try reader.string(); name(path == "." ? "/home" : path, id)
        case 7:
            let path = try reader.string()
            if let node = nodes[path] { packet(105, id, Self.attributes(node)) } else { status(id, 2) }
        case 8:
            let handle = try reader.string()
            guard let handle = handles[handle], let node = nodes[handle.path] else { status(id, 4); return }
            packet(105, id, Self.attributes(node))
        case 11:
            let path = try reader.string()
            guard nodes[path]?.attributes.kind == .directory else { status(id, 2); return }; newHandle(path, id)
        case 12:
            let token = try reader.string()
            guard var handle = handles[token] else { status(id, 4); return }
            if handle.listed { status(id, 1); return }
            handle.listed = true; handles[token] = handle
            let prefix = handle.path == "/" ? "/" : handle.path + "/"
            let children = nodes.keys.filter { $0.hasPrefix(prefix) && !$0.dropFirst(prefix.count).isEmpty && !$0.dropFirst(prefix.count).contains("/") }.sorted()
            var body = SFTPWire.uint32(UInt32(children.count + 2))
            for dot in [".", ".."] { body += SFTPWire.string(dot) + SFTPWire.string("") + Self.attributes(Node(mode: 0o40700)) }
            for path in children { body += SFTPWire.string(String(path.dropFirst(prefix.count))) + SFTPWire.string("not an ls parser\n") + Self.attributes(nodes[path]!) }
            packet(104, id, body)
        case 3:
            let path = try reader.string(), flags = try reader.uint32(); _ = try reader.attributes()
            if flags == 0x2A {
                guard nodes[path] == nil else { status(id, 4); return }
                nodes[path] = Node(); newHandle(path, id)
            } else if flags == 1, nodes[path]?.attributes.kind == .file { newHandle(path, id) }
            else { status(id, 2) }
        case 4:
            let token = try reader.string(); handles.removeValue(forKey: token); status(id, 0)
        case 5:
            let token = try reader.string(), offset = try reader.uint64(), count = try reader.uint32(); lastOffset = offset
            guard let handle = handles[token], let data = nodes[handle.path]?.data else { status(id, 4); return }
            guard offset < UInt64(data.count) else { status(id, 1); return }
            let length = min(Int(count), shortRead ? shortReadSize : Int(count), data.count - Int(offset))
            packet(103, id, SFTPWire.string(data.subdata(in: Int(offset)..<(Int(offset) + length))))
        case 6:
            let token = try reader.string(), offset = try reader.uint64(), bytes = try reader.data()
            writeCount += 1
            if failWriteAt == writeCount { status(id, 4); return }
            guard let handle = handles[token], var node = nodes[handle.path], offset == UInt64(node.data.count) else { status(id, 4); return }
            node.data.append(bytes); nodes[handle.path] = node; onWrite?(); status(id, 0)
        case 14:
            let path = try reader.string(); _ = try reader.attributes()
            guard nodes[path] == nil else { status(id, 4); return }; nodes[path] = Node(mode: 0o40700); status(id, 0)
        case 18:
            let old = try reader.string(), new = try reader.string()
            guard let node = nodes[old], nodes[new] == nil else { status(id, 4); return }
            nodes[new] = node; nodes.removeValue(forKey: old); status(id, 0)
        case 13, 15:
            let path = try reader.string()
            guard let node = nodes[path], type == 15 ? node.attributes.kind == .directory : node.attributes.kind != .directory else { status(id, 4); return }
            guard !nodes.keys.contains(where: { $0.hasPrefix(path + "/") }) else { status(id, 4); return }
            nodes.removeValue(forKey: path); status(id, 0)
        default: status(id, 8)
        }
    }
    func receive() throws -> Data {
        guard !replies.isEmpty else { throw SFTPError.invalidPacket }
        let reply = reverseReplies ? replies.removeLast() : replies.removeFirst()
        return transform?(reply) ?? reply
    }
    func close() { closed = true }
}
