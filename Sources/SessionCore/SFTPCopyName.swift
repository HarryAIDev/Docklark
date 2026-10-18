import Foundation

/// Transfer-only naming policy. Browser rename and create-folder actions remain literal.
enum SFTPCopyName {
    static func candidate(_ original: String, directory: Bool, attempt: Int, converted: Bool = false) throws -> String {
        if !converted { try SFTPPath.validateName(original) }
        else {
            guard !original.isEmpty, original != ".", original != "..", !original.contains("/"), !original.utf8.contains(0) else { throw SFTPError.invalidPath }
        }
        if attempt == 0, original.utf8.count <= 255 { return original }
        var stem = original, suffix = ""
        if !directory {
            let compounds = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz4", ".tar.lz", ".tar.z"]
            if let compound = compounds.first(where: { original.count > $0.count && original.lowercased().hasSuffix($0) }) {
                suffix = String(original.suffix(compound.count)); stem = String(original.dropLast(compound.count))
            } else if let dot = original.lastIndex(of: "."), dot != original.startIndex {
                suffix = String(original[dot...]); stem = String(original[..<dot])
            }
        }
        if converted, suffix.utf8.count > 64 { stem += suffix; suffix = "" }
        var previous = 0
        if attempt > 0, stem.hasSuffix(")"), let opening = stem.lastIndex(of: "(") {
            let digits = stem[stem.index(after: opening)..<stem.index(before: stem.endIndex)]
            if !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(digits), value > 0 {
                previous = value; stem = String(stem[..<opening])
            }
        }
        let (number, overflow) = previous.addingReportingOverflow(attempt)
        guard !overflow else { throw SFTPError.limit }
        let numbering = attempt == 0 ? "" : "(\(number))"
        if converted { stem = boundedStem(stem, bytes: 255 - suffix.utf8.count - numbering.utf8.count) }
        let result = stem + numbering + suffix
        try SFTPPath.validateName(result)
        return result
    }

    private static func boundedStem(_ text: String, bytes: Int) -> String {
        let characters = Array(text); var i = 0, result = ""
        while i < characters.count {
            let count = characters[i] == "%" && i + 2 < characters.count &&
                characters[(i + 1)...(i + 2)].allSatisfy({ $0.isHexDigit }) ? 3 : 1
            let token = String(characters[i..<(i + count)])
            guard result.utf8.count + token.utf8.count <= bytes else { break }
            result += token; i += count
        }
        return result
    }

    static func available<Result>(_ original: String, directory: Bool, converted: Bool = false, cancellation: SFTPCancellation,
                                  operation: (String) throws -> Result) throws -> Result {
        for attempt in 0..<SFTPWire.maximumEntries {
            try cancellation.check()
            let name = try candidate(original, directory: directory, attempt: attempt, converted: converted)
            do { return try operation(name) }
            catch SFTPError.collision { continue }
        }
        throw SFTPError.limit
    }
}

/// One plan may have several workers publishing files simultaneously.
final class SFTPDestinationClaims: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [SFTPDestination: [SFTPName]] = [:]
    private let reserve: @Sendable (SFTPDestination) -> Bool
    init(reserve: @escaping @Sendable (SFTPDestination) -> Bool) { self.reserve = reserve }
    func claim(_ path: SFTPDestination, owner: [SFTPName]) -> Bool {
        lock.withLock {
            if let existing = owners[path] { return existing == owner }
            guard reserve(path) else { return false }
            owners[path] = owner; return true
        }
    }
}
