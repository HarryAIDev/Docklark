import Foundation

/// One endpoint policy for both auxiliary consumers. Never trim/rewrite an authenticated
/// entry, consult ~/.ssh/config, or open a network connection during validation.
public struct SSHEntryValidation: Equatable, Sendable {
    public static let revision = "endpoint-ascii-v1"
    public let pathIsValid: Bool
    public let hostByteCount: Int
    public let hostStartsWithDash: Bool
    public let invalidHostByteOffset: Int?
    public let portIsValid: Bool
    public let userByteCount: Int
    public let userStartsWithDash: Bool
    public let invalidUserScalarOffset: Int?

    public init(socketPath: String, host: String, port: Int, username: String) {
        pathIsValid = SSHControlPath.isSafeForMultiplexing(socketPath)
        hostByteCount = host.utf8.count
        hostStartsWithDash = host.utf8.first == 45
        var invalidHost: Int?
        // Match the existing ASCII allow-list, including IPv6 and scoped addresses.
        // Explicit byte comparisons avoid passing a Foundation bound method as a predicate.
        for (offset, byte) in host.utf8.enumerated() {
            let allowed = (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) ||
                (byte >= 97 && byte <= 122) || byte == 46 || byte == 45 ||
                byte == 95 || byte == 58 || byte == 37
            if !allowed { invalidHost = offset; break }
        }
        invalidHostByteOffset = invalidHost
        portIsValid = port >= 1 && port <= 65535
        userByteCount = username.utf8.count
        userStartsWithDash = username.utf8.first == 45
        var invalidUser: Int?
        for (offset, scalar) in username.unicodeScalars.enumerated() {
            // Preserve Unicode login names, but never permit whitespace/control/format
            // scalars (including NUL, C1, bidi controls and zero-width separators).
            if scalar.properties.isWhitespace || Self.isControlScalar(scalar) {
                invalidUser = offset; break
            }
        }
        invalidUserScalarOffset = invalidUser
    }

    static func isControlScalar(_ scalar: UnicodeScalar) -> Bool {
        let category = scalar.properties.generalCategory
        return category == .control || category == .format
    }

    public var failures: [String] {
        var result: [String] = []
        if !pathIsValid { result.append("control_path") }
        if hostByteCount == 0 { result.append("host_empty") }
        if hostByteCount > 253 { result.append("host_length") }
        if hostStartsWithDash { result.append("host_option_prefix") }
        if invalidHostByteOffset != nil { result.append("host_character") }
        if !portIsValid { result.append("port_range") }
        if userByteCount == 0 { result.append("user_empty") }
        if userByteCount > 256 { result.append("user_length") }
        if userStartsWithDash { result.append("user_option_prefix") }
        if invalidUserScalarOffset != nil { result.append("user_character") }
        return result
    }
    public var isValid: Bool { failures.isEmpty }

    /// Do not include host/login values, offending characters, commands, keys or paths.
    /// Use user_* rather than username_* so non-secret predicates survive log redaction.
    public var fields: [String: String] {
        ["endpoint_validator": Self.revision, "endpoint_ok": String(isValid),
         "failed_checks": failures.isEmpty ? "none" : failures.joined(separator: ","),
         "control_path_ok": String(pathIsValid), "host_bytes": String(hostByteCount),
         "host_present": String(hostByteCount > 0), "host_length_ok": String(hostByteCount <= 253),
         "host_prefix_ok": String(!hostStartsWithDash), "host_ascii_ok": String(invalidHostByteOffset == nil),
         "host_invalid_byte_offset": invalidHostByteOffset.map(String.init) ?? "none",
         "port_ok": String(portIsValid), "user_bytes": String(userByteCount),
         "user_present": String(userByteCount > 0), "user_length_ok": String(userByteCount <= 256),
         "user_prefix_ok": String(!userStartsWithDash), "user_characters_ok": String(invalidUserScalarOffset == nil),
         "user_invalid_scalar_offset": invalidUserScalarOffset.map(String.init) ?? "none"]
    }

    enum Consumer: String { case monitor, sftp }
    func record(consumer: Consumer, generation: UUID, logger: RuntimeLog = .shared) {
        let values = fields.merging(["consumer": consumer.rawValue, "generation": generation.uuidString]) { _, new in new }
        if isValid {
            logger.debug("ssh", "endpoint_validated", fields: values)
        } else {
            logger.record(.error, "ssh", "endpoint_validation_failed", fields: values,
                throttleKey: "endpoint." + consumer.rawValue + generation.uuidString + failures.joined(separator: ","))
        }
    }
}
