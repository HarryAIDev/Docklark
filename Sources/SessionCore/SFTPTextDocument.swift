import Foundation

/// Keeps the original representation separate from the editor's Unicode text.
public struct SFTPTextDocument: Equatable, Sendable {
    public enum Encoding: String, CaseIterable, Sendable {
        case utf8 = "UTF-8", utf16LE = "UTF-16 LE", utf16BE = "UTF-16 BE", gb18030 = "GB18030"
        public var stringEncoding: String.Encoding {
            switch self {
            case .utf8: .utf8
            case .utf16LE: .utf16LittleEndian
            case .utf16BE: .utf16BigEndian
            case .gb18030: SFTPTextSnapshot.gb18030
            }
        }
    }
    public let text: String
    public let encoding: Encoding
    public let byteOrderMark: Data
    public var lineEnding: String { Self.lineEnding(in: text) }
    public static func lineEnding(in text: String) -> String {
        var lf = 0, cr = 0, pairs = 0, previousCR = false
        for byte in text.utf8 {
            if byte == 10 { lf += 1; if previousCR { pairs += 1 } }
            if byte == 13 { cr += 1 }
            previousCR = byte == 13
        }
        if pairs > 0 { return pairs == lf && pairs == cr ? "CRLF" : "Mixed" }
        if cr > 0 { return lf == 0 ? "CR" : "Mixed" }
        return "LF"
    }
    public static func decode(_ data: Data, as requested: Encoding? = nil) -> Self? {
        let marks: [(Data, Encoding)] = [(Data([0xEF, 0xBB, 0xBF]), .utf8), (Data([0xFF, 0xFE]), .utf16LE), (Data([0xFE, 0xFF]), .utf16BE)]
        let detected = marks.first { data.starts(with: $0.0) }
        let encoding = requested ?? detected?.1 ?? .utf8
        let mark = detected?.1 == encoding ? detected!.0 : Data()
        let body = data.dropFirst(mark.count)
        guard let text = String(data: body, encoding: encoding.stringEncoding),
              !text.unicodeScalars.contains(where: { $0.value == 0 || ($0.value < 32 && ![9, 10, 13, 12].contains($0.value)) }),
              text.data(using: encoding.stringEncoding, allowLossyConversion: false) == body else { return nil }
        return Self(text: text, encoding: encoding, byteOrderMark: mark)
    }
    public func encode(_ text: String) -> Data? {
        guard let body = text.data(using: encoding.stringEncoding, allowLossyConversion: false) else { return nil }
        return byteOrderMark + body
    }
}
