import Foundation
import CSafeFiles
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Borrowed directory descriptor; every call is serialized by RuntimeLog's lock.
/// Only recognized, owned, single-link regular files are read, renamed or pruned.
final class RuntimeLogFiles {
    private struct Entry {
        var name: String
        let identity: Identity
        let data: Data
        let first: Date?
        let last: Date?
        let modified: Date
    }
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }
    private struct Current {
        let name: String
        let identity: Identity
        let first: Date
        var last: Date
        var size: Int
    }
    private let directory: Int32
    private let maximumBytes: Int
    private let archives: Int
    private let timestamp = DateFormatter()
    private let iso = ISO8601DateFormatter()
    private let plainISO = ISO8601DateFormatter()
    private var current: Current?
    private var prepared = false
    private static let managedName = try! NSRegularExpression(pattern:
        #"^runtime(?:\.[1-8])?\.log$|^runtime\.[0-9]{8}-[0-9]{2}-[0-9]{2}-[0-9]{2}_(?:current|[0-9]{8}-[0-9]{2}-[0-9]{2}-[0-9]{2})(?:\.[1-9][0-9]{0,4})?\.log$"#)

    init(directory: Int32, maximumBytes: Int, archives: Int, timeZone: TimeZone) {
        self.directory = directory; self.maximumBytes = maximumBytes; self.archives = archives
        timestamp.locale = Locale(identifier: "en_US_POSIX")
        timestamp.calendar = Calendar(identifier: .gregorian)
        timestamp.timeZone = timeZone; timestamp.dateFormat = "yyyyMMdd-HH-mm-ss"
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func prepare() throws {
        guard !prepared else { return }
        // Validate the complete inventory before migrating any name. A partially
        // migrated directory is safe to retry because publication never replaces.
        for entry in try entries() where entry.name == "runtime.log" ||
            !entry.name.contains("_") || entry.name.contains("_current") {
            guard let first = entry.first, let last = entry.last else { continue }
            try validate(entry.name, identity: entry.identity, size: entry.data.count)
            _ = try rename(entry.name, stem: archiveStem(first: first, last: last))
        }
        prepared = true
    }

    func append(_ data: Data, at date: Date) throws {
        try prepare()
        if let current, current.size > maximumBytes - data.count { try sealCurrent() }
        if current == nil {
            // Leave one slot for the new current file. Unparseable legacy logs
            // are preserved; if they fill the budget, fail rather than erase them.
            try prune(keeping: archives)
            let stem = "runtime.\(timestamp.string(from: date))_current"
            let (name, fd) = try create(stem: stem)
            defer { RuntimeLog.closeFD(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw RuntimeLog.systemError() }
            current = Current(name: name, identity: Identity(info), first: date, last: date, size: 0)
        }
        guard var active = current else { throw RuntimeLog.unsafeFile() }
        let fd = try RuntimeLog.openPrivateFile(directory: directory, name: active.name, flags: O_WRONLY | O_APPEND)
        defer { RuntimeLog.closeFD(fd) }
        try validate(fd, identity: active.identity, size: active.size)
        try RuntimeLog.writeAll(data, to: fd)
        active.last = date; active.size += data.count; current = active
    }

    func sealCurrent() throws {
        guard let active = current else { return }
        let fd = try RuntimeLog.openPrivateFile(directory: directory, name: active.name, flags: O_RDWR)
        defer { RuntimeLog.closeFD(fd) }
        try validate(fd, identity: active.identity, size: active.size)
        if active.size == 0 {
            guard unlinkat(directory, active.name, 0) == 0 else { throw RuntimeLog.systemError() }
            current = nil; return
        }
        guard fsync(fd) == 0 else { throw RuntimeLog.systemError() }
        _ = try rename(active.name, stem: archiveStem(first: active.first, last: active.last))
        current = nil
    }

    func snapshot() throws -> Data {
        let logs = try entries()
        // A bounded export must never silently omit an unexpected surplus.
        guard logs.count <= archives + 1 else { throw RuntimeLog.unsafeFile() }
        var result = Data()
        for entry in logs {
            result.append(Data("\n--- \(entry.name) ---\n".utf8))
            result.append(entry.data)
        }
        return result
    }

    private func archiveStem(first: Date, last: Date) -> String {
        "runtime.\(timestamp.string(from: first))_\(timestamp.string(from: last))"
    }
    private func candidate(_ stem: String, _ index: Int) -> String {
        stem + (index == 0 ? "" : ".\(index)") + ".log"
    }
    private func nameOrder(_ name: String) -> (stem: String, index: Int) {
        let base = String(name.dropLast(4))
        if base.contains("_"), let dot = base.lastIndex(of: "."),
           let index = Int(base[base.index(after: dot)...]) {
            return (String(base[..<dot]), index)
        }
        return (base, 0)
    }
    private func create(stem: String) throws -> (String, Int32) {
        for index in try nextIndex(stem: stem)...10_000 {
            let name = candidate(stem, index)
            let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            if fd >= 0 {
                do { try RuntimeLog.checkPrivateFile(fd); return (name, fd) }
                catch { RuntimeLog.closeFD(fd); throw error }
            }
            guard errno == EEXIST else { throw RuntimeLog.systemError() }
        }
        throw RuntimeLog.unsafeFile()
    }
    private func rename(_ source: String, stem: String) throws -> String {
        for index in try nextIndex(stem: stem)...10_000 {
            let destination = candidate(stem, index)
            if xs_publish_at(directory, source, destination) == 0 { return destination }
            guard errno == EEXIST else { throw RuntimeLog.systemError() }
        }
        throw RuntimeLog.unsafeFile()
    }
    private func nextIndex(stem: String) throws -> Int {
        // Do not recycle a pruned suffix within a second: numeric order must
        // remain chronological even when every rotation has identical dates.
        var next = 0
        for name in try names() {
            if name == stem + ".log" { next = max(next, 1) }
            else if name.hasPrefix(stem + "."), let index = Int(name.dropFirst(stem.count + 1).dropLast(4)) {
                next = max(next, index + 1)
            }
        }
        guard next <= 10_000 else { throw RuntimeLog.unsafeFile() }
        return next
    }
    private func prune(keeping count: Int) throws {
        let logs = try entries(), removeCount = max(0, logs.count - count)
        let candidates = logs.filter { $0.first != nil && $0.last != nil }
        guard candidates.count >= removeCount else { throw RuntimeLog.unsafeFile() }
        for entry in candidates.prefix(removeCount) {
            try validate(entry.name, identity: entry.identity, size: entry.data.count)
            guard unlinkat(directory, entry.name, 0) == 0 else { throw RuntimeLog.systemError() }
        }
    }
    private func validate(_ name: String, identity: Identity, size: Int) throws {
        let fd = try RuntimeLog.openPrivateFile(directory: directory, name: name, flags: O_RDONLY)
        defer { RuntimeLog.closeFD(fd) }
        try validate(fd, identity: identity, size: size)
    }
    private func validate(_ fd: Int32, identity: Identity, size: Int) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RuntimeLog.systemError() }
        guard Identity(info) == identity, info.st_size == off_t(size) else { throw RuntimeLog.unsafeFile() }
    }

    private func names() throws -> [String] {
        // A fresh descriptor avoids sharing a directory iteration offset with
        // subsequent enumerations. Never re-resolve the user-visible directory.
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw RuntimeLog.systemError() }
        guard let stream = fdopendir(fd) else { RuntimeLog.closeFD(fd); throw RuntimeLog.systemError() }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw RuntimeLog.systemError() }
                break
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(item.pointee.d_reclen)) { String(cString: $0) }
            }
            guard Self.managedName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil else { continue }
            names.append(name)
            guard names.count <= 64 else { throw RuntimeLog.unsafeFile() }
        }
        return names
    }
    private func entries() throws -> [Entry] {
        try names().map { name in
            let fd = try RuntimeLog.openPrivateFile(directory: directory, name: name, flags: O_RDONLY)
            defer { RuntimeLog.closeFD(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw RuntimeLog.systemError() }
            guard info.st_size >= 0, info.st_size <= off_t(maximumBytes) else { throw RuntimeLog.unsafeFile() }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
            while data.count < Int(info.st_size) {
                let count = read(fd, &buffer, min(buffer.count, Int(info.st_size) - data.count))
                if count < 0 { if errno == EINTR { continue }; throw RuntimeLog.systemError() }
                guard count > 0 else { throw RuntimeLog.unsafeFile() }
                data.append(contentsOf: buffer.prefix(count))
            }
            try validate(fd, identity: Identity(info), size: data.count)
            var first: Date?, last: Date?
            // Ignore a torn last record, not an entire otherwise readable log.
            for line in data.split(separator: 10) {
                guard let entry = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let value = entry["time"] as? String,
                      let time = iso.date(from: value) ?? plainISO.date(from: value) else { continue }
                if first == nil { first = time }; last = time
            }
            #if canImport(Darwin)
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            #else
            let modified = Date(timeIntervalSince1970: Double(info.st_mtim.tv_sec) + Double(info.st_mtim.tv_nsec) / 1e9)
            #endif
            return Entry(name: name, identity: Identity(info), data: data, first: first, last: last, modified: modified)
        }.sorted {
            let left = $0.first ?? $0.modified, right = $1.first ?? $1.modified
            if left != right { return left < right }
            if $0.last != $1.last { return ($0.last ?? $0.modified) < ($1.last ?? $1.modified) }
            let leftName = nameOrder($0.name), rightName = nameOrder($1.name)
            if leftName.stem == rightName.stem { return leftName.index < rightName.index }
            return leftName.stem.compare(rightName.stem, options: .numeric) == .orderedAscending
        }
    }
}
