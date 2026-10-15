import Foundation

/// Transfer-only naming policy. Browser rename and create-folder actions remain literal.
enum SFTPCopyName {
    static func candidate(_ original: String, directory: Bool, attempt: Int) throws -> String {
        try SFTPPath.validateName(original)
        guard attempt > 0 else { return original }
        var stem = original, suffix = ""
        if !directory {
            let compounds = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz4", ".tar.lz", ".tar.z"]
            if let compound = compounds.first(where: { original.count > $0.count && original.lowercased().hasSuffix($0) }) {
                suffix = String(original.suffix(compound.count)); stem = String(original.dropLast(compound.count))
            } else if let dot = original.lastIndex(of: "."), dot != original.startIndex {
                suffix = String(original[dot...]); stem = String(original[..<dot])
            }
        }
        var previous = 0
        if stem.hasSuffix(")"), let opening = stem.lastIndex(of: "(") {
            let digits = stem[stem.index(after: opening)..<stem.index(before: stem.endIndex)]
            if !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(digits), value > 0 {
                previous = value; stem = String(stem[..<opening])
            }
        }
        let (number, overflow) = previous.addingReportingOverflow(attempt)
        guard !overflow else { throw SFTPError.limit }
        let result = stem + "(\(number))" + suffix
        try SFTPPath.validateName(result)
        return result
    }

    static func available<Result>(_ original: String, directory: Bool, cancellation: SFTPCancellation,
                                  operation: (String) throws -> Result) throws -> Result {
        for attempt in 0..<SFTPWire.maximumEntries {
            try cancellation.check()
            let name = try candidate(original, directory: directory, attempt: attempt)
            do { return try operation(name) }
            catch SFTPError.collision { continue }
        }
        throw SFTPError.limit
    }
}

/// One plan may have several workers publishing files simultaneously.
final class SFTPDestinationClaims: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [String: [String]] = [:]
    private let reserve: @Sendable (String) -> Bool
    init(reserve: @escaping @Sendable (String) -> Bool) { self.reserve = reserve }
    func claim(_ path: String, owner: [String]) -> Bool {
        lock.withLock {
            if let existing = owners[path] { return existing == owner }
            guard reserve(path) else { return false }
            owners[path] = owner; return true
        }
    }
}
