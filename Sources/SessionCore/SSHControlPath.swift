import Foundation

/// A byte-level policy shared by every producer and consumer of the local control socket.
/// Do not rely on Foundation CharacterSet or String separator overloads for ASCII addresses.
public enum SSHControlPath {
    // Darwin sun_path: 104 bytes including NUL; OpenSSH adds '.' and 16 random bytes.
    public static let maximumPathBytes = 104 - 1 - 17
    public static let aliasReserveBytes = 8
    public static let validatorRevision = "ascii-v2"

    public static func sessionDirectory(id: UUID = UUID()) -> URL {
        URL(fileURLWithPath: sessionDirectoryPath(id: id), isDirectory: true)
    }
    public static func sessionDirectoryPath(id: UUID = UUID()) -> String {
        let token = String(decoding: id.uuidString.utf8.filter { $0 != 45 }, as: UTF8.self)
        return "/tmp/docklark-\(token)"
    }
    public static func isSafeForMultiplexing(_ path: String) -> Bool { validation(path).isValid }

    public struct Validation: Sendable {
        public let byteCount: Int
        public let prefixMatches: Bool
        public let directoryPresent: Bool
        public let socketPresent: Bool
        public let separatorCount: Int
        public let invalidByteOffset: Int?
        public let invalidByte: UInt8?
        public var lengthFits: Bool { byteCount <= maximumPathBytes }
        public var aliasFits: Bool { byteCount <= maximumPathBytes - aliasReserveBytes }
        public var isValid: Bool {
            lengthFits && prefixMatches && directoryPresent && socketPresent &&
                separatorCount == 3 && invalidByteOffset == nil
        }
        /// These are the exact predicates used above, not a second diagnostic implementation.
        public var fields: [String: String] {
            ["validator": validatorRevision, "path_bytes": String(byteCount),
             "path_limit": String(maximumPathBytes), "length_ok": String(lengthFits),
             "alias_reserve_bytes": String(aliasReserveBytes), "alias_ok": String(aliasFits),
             "prefix_ok": String(prefixMatches), "directory_present": String(directoryPresent),
             "socket_present": String(socketPresent), "separator_count": String(separatorCount),
             "ascii_ok": String(invalidByteOffset == nil),
             "invalid_byte_offset": invalidByteOffset.map(String.init) ?? "none",
             "invalid_byte_hex": invalidByte.map { String($0, radix: 16) } ?? "none",
             "validation_ok": String(isValid)]
        }
    }
    public static func validation(_ path: String) -> Validation {
        let bytes = Array(path.utf8), prefix = Array("/tmp/docklark-".utf8)
        let prefixMatches = bytes.starts(with: prefix)
        var separators = 0, boundary: Int?, invalid: Int?
        for (index, byte) in bytes.enumerated() {
            if byte == 47 {
                separators += 1
                if index >= prefix.count, boundary == nil { boundary = index }
            }
            if invalid == nil && !(byte == 47 || byte == 45 || (48...57).contains(byte) ||
                                   (65...90).contains(byte) || (97...122).contains(byte)) { invalid = index }
        }
        return Validation(byteCount: bytes.count, prefixMatches: prefixMatches,
            directoryPresent: prefixMatches && (boundary.map { $0 > prefix.count } ?? false),
            socketPresent: boundary.map { $0 + 1 < bytes.count } ?? false,
            separatorCount: separators, invalidByteOffset: invalid,
            invalidByte: invalid.map { bytes[$0] })
    }
}
