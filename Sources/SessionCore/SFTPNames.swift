import Foundation

/// A remote name is an opaque sequence of bytes. Display text is never a wire path.
public struct SFTPName: Hashable, Sendable, Codable, ExpressibleByStringLiteral {
    public let rawBytes: Data
    public init(_ text: String) { rawBytes = Data(text.utf8) }
    public init(rawBytes: Data) { self.rawBytes = rawBytes }
    public init(stringLiteral value: String) { self.init(value) }
    public var utf8: String? { String(data: rawBytes, encoding: .utf8) }
    public var needsConversion: Bool { utf8 == nil }
    public var display: String { SFTPByteText.display(rawBytes) }
    public var hex: String { rawBytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
    public var isHidden: Bool { rawBytes.first == 46 }
    public func validate() throws {
        guard !rawBytes.isEmpty, rawBytes.count <= 255, !rawBytes.contains(0), !rawBytes.contains(47),
              rawBytes != Data([46]), rawBytes != Data([46, 46]) else { throw SFTPError.invalidPath }
    }
    public func localString() throws -> String {
        try validate()
        guard let utf8 else { throw SFTPError.invalidPath }
        return utf8
    }
    /// Encoding conversion is only for a new local name, never for a remote request.
    public var localName: String {
        if let utf8 { return utf8 }
        return SFTPByteText.parts(rawBytes).map { text, byte in
            if let text, text != "%", !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return text }
            return (text.map { Data($0.utf8) } ?? Data([byte])).map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }
    public init(from decoder: any Decoder) throws {
        rawBytes = try decoder.singleValueContainer().decode(Data.self)
        try validate()
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer(); try container.encode(rawBytes)
    }
}

public struct SFTPRemotePath: Hashable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawBytes: Data
    public init(_ text: String) { rawBytes = Data(text.utf8) }
    public init(rawBytes: Data) { self.rawBytes = rawBytes }
    public init(stringLiteral value: String) { self.init(value) }
    public var utf8: String? { String(data: rawBytes, encoding: .utf8) }
    public var display: String { SFTPByteText.display(rawBytes) }
    public var description: String { display }
    public var isAbsolute: Bool { rawBytes.first == 47 }
    public var isEmpty: Bool { rawBytes.isEmpty }
    public var components: [SFTPName] { rawBytes.split(separator: 47).map { SFTPName(rawBytes: Data($0)) } }
    public var lastName: SFTPName? { components.last }
    public var parent: Self {
        let parts = components.dropLast().map(\.rawBytes)
        return Self(rawBytes: Data([47]) + parts.reduce(into: Data()) { result, part in
            if !result.isEmpty { result.append(47) }; result.append(part)
        })
    }
    public func validate() throws {
        guard rawBytes.count <= 16_384, !rawBytes.contains(0) else { throw SFTPError.invalidPath }
    }
    public func localString() throws -> String {
        try validate(); guard let utf8 else { throw SFTPError.invalidPath }; return utf8
    }
    public func appending(_ name: SFTPName) throws -> Self {
        try validate(); try name.validate()
        let separator = rawBytes.isEmpty || rawBytes.last == 47 ? Data() : Data([47])
        let result = Self(rawBytes: rawBytes + separator + name.rawBytes)
        try result.validate(); return result
    }
    public func appending(_ name: String) throws -> Self { try appending(SFTPName(name)) }
    public func contains(_ other: Self) -> Bool {
        self == other || (rawBytes == Data([47]) && other.isAbsolute) ||
            other.rawBytes.starts(with: rawBytes + (rawBytes.last == 47 ? Data() : Data([47])))
    }
    /// Conservative conflict key only; never rewrite a request through lexical normalization.
    var reservation: Self {
        guard isAbsolute, !components.contains(where: { $0.rawBytes == Data([46, 46]) }) else { return "/" }
        let parts = components.filter { $0.rawBytes != Data([46]) }
        let bytes = parts.reduce(into: Data()) { $0.append(47); $0.append($1.rawBytes) }
        return Self(rawBytes: bytes.isEmpty ? Data([47]) : bytes)
    }
    public init(from decoder: any Decoder) throws {
        rawBytes = try decoder.singleValueContainer().decode(Data.self)
        try validate()
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer(); try container.encode(rawBytes)
    }
}

enum SFTPByteText {
    // Decode one valid scalar at a time, retaining every invalid byte separately.
    static func parts(_ data: Data) -> [(String?, UInt8)] {
        let bytes = Array(data); var result: [(String?, UInt8)] = [], i = 0
        while i < bytes.count {
            let byte = bytes[i]
            let length = byte < 0x80 ? 1 : ((0xC2...0xDF).contains(byte) ? 2 : ((0xE0...0xEF).contains(byte) ? 3 : ((0xF0...0xF4).contains(byte) ? 4 : 0)))
            if length > 0, i + length <= bytes.count, let text = String(bytes: bytes[i..<(i + length)], encoding: .utf8) {
                result.append((text, byte)); i += length
            } else { result.append((nil, byte)); i += 1 }
        }
        return result
    }
    static func display(_ bytes: Data) -> String {
        if let text = String(data: bytes, encoding: .utf8) {
            return String(String.UnicodeScalarView(text.unicodeScalars.map {
                CharacterSet.controlCharacters.contains($0) ? UnicodeScalar(0xFFFD)! : $0
            }))
        }
        return parts(bytes).map { text, byte in
            if let text {
                if text == "\\" { return "\\\\" }
                if !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return text }
            }
            return (text.map { Data($0.utf8) } ?? Data([byte])).map { String(format: "\\x%02X", $0) }.joined()
        }.joined()
    }
}

public struct SFTPNameConversion: Sendable, Equatable {
    public let source: SFTPRemotePath
    public let destination: String
    public var description: String { source.display + " → " + SFTPPath.display(destination) }
}

/// Reservation identity: byte-exact remotely; native path comparisons locally.
enum SFTPDestination: Hashable, Sendable {
    case remote(SFTPRemotePath), local(String)
    var display: String { switch self { case .remote(let path): path.display; case .local(let path): SFTPPath.display(path) } }
    var remote: Bool { if case .remote = self { return true }; return false }
    func contains(_ other: Self) -> Bool {
        switch (self, other) {
        case (.remote(let a), .remote(let b)): a.reservation.contains(b.reservation)
        case (.local(let a), .local(let b)): a == b || a == "/" || b.hasPrefix(a + "/")
        default: false
        }
    }
}

public enum SFTPLocalName {
    public static func suggested(_ name: SFTPName, directory: Bool) throws -> String {
        try name.validate()
        return try SFTPCopyName.candidate(name.localName, directory: directory, attempt: 0, converted: name.needsConversion)
    }
}
