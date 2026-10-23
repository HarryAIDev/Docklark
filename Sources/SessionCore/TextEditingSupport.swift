import Foundation

public struct TextLineIndex: Sendable {
    public let starts: [Int]
    public let length: Int
    public init(_ text: String) {
        let text = text as NSString; length = text.length
        var starts = [0], cursor = 0
        while cursor < text.length {
            var end = 0
            text.getLineStart(nil, end: &end, contentsEnd: nil, for: NSRange(location: cursor, length: 0))
            guard end > cursor else { break }
            if end < text.length { starts.append(end) }
            cursor = end
        }
        if text.length > 0 {
            let last = text.character(at: text.length - 1)
            if [10, 13, 0x2028, 0x2029].contains(last) { starts.append(text.length) }
        }
        self.starts = starts
    }
    public func line(at location: Int) -> Int {
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= max(0, min(location, length)) { low = middle + 1 } else { high = middle }
        }
        return max(1, low)
    }
    public func range(of line: Int) -> NSRange? {
        guard line >= 1, line <= starts.count else { return nil }
        let start = starts[line - 1], end = line < starts.count ? starts[line] : length
        return NSRange(location: start, length: end - start)
    }
}

public struct TextDifference: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case context, removed, added }
    public struct Line: Equatable, Sendable {
        public let kind: Kind
        public let text: String
    }
    public let lines: [Line]
    public let additions: Int
    public let removals: Int
    public let isTruncated: Bool
    public let isCoarse: Bool
    public static func make(original: String, edited: String, maximumLines: Int = 600, maximumCharacters: Int = 120000) -> Self {
        let old = original.components(separatedBy: "\n"), new = edited.components(separatedBy: "\n")
        var prefix = 0, suffix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        while suffix < min(old.count, new.count) - prefix, old[old.count - suffix - 1] == new[new.count - suffix - 1] { suffix += 1 }
        let a = Array(old[prefix..<(old.count - suffix)]), b = Array(new[prefix..<(new.count - suffix)])
        let coarse = a.count + b.count > 2000 || a.count * b.count > 1_000_000
        var output: [Line] = [], additions = 0, removals = 0, characters = 0, truncated = false
        func append(_ kind: Kind, _ text: String) {
            if kind == .added { additions += 1 }; if kind == .removed { removals += 1 }
            guard output.count < maximumLines, characters + text.utf8.count < maximumCharacters else { truncated = true; return }
            output.append(.init(kind: kind, text: text)); characters += text.utf8.count
        }
        for line in old[max(0, prefix - 3)..<prefix] { append(.context, line) }
        if coarse {
            for line in a { append(.removed, line) }; for line in b { append(.added, line) }
        } else {
            let delta = b.difference(from: a)
            var removed = Set<Int>(), added = Set<Int>()
            for change in delta {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): added.insert(offset)
                }
            }
            var i = 0, j = 0
            while i < a.count || j < b.count {
                if i < a.count, removed.contains(i) { append(.removed, a[i]); i += 1 }
                else if j < b.count, added.contains(j) { append(.added, b[j]); j += 1 }
                else if i < a.count, j < b.count { append(.context, a[i]); i += 1; j += 1 }
                else { break }
            }
        }
        for line in new[(new.count - suffix)..<min(new.count, new.count - suffix + 3)] { append(.context, line) }
        return .init(lines: output, additions: additions, removals: removals, isTruncated: truncated, isCoarse: coarse)
    }
}
