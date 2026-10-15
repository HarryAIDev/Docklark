import Foundation

/// Wire constants from the published ZMODEM specification, not terminal text patterns.
public enum ZFrame: UInt8, Sendable {
    case rqinit = 0, rinit = 1, sinit = 2, ack = 3, file = 4, skip = 5, nak = 6
    case abort = 7, fin = 8, rpos = 9, data = 10, eof = 11, ferr = 12, crc = 13
    case challenge = 14, compl = 15, can = 16, freecnt = 17, command = 18
}
public enum ZFormat: UInt8, Sendable { case binary16 = 65, hex = 66, binary32 = 67 }
public enum ZEnd: UInt8, Sendable {
    case end = 104, stream = 105, ackContinue = 106, ackEnd = 107
    public var endsFrame: Bool { self == .end || self == .ackEnd }
    public var needsAck: Bool { self == .ackContinue || self == .ackEnd }
}
public struct ZHeader: Equatable, Sendable {
    public let type: UInt8
    public let bytes: [UInt8]
    public let format: ZFormat
    public var position: UInt32 { bytes.enumerated().reduce(0) { $0 | (UInt32($1.element) << ($1.offset * 8)) } }
    public init(_ type: ZFrame, position: UInt32 = 0, format: ZFormat = .hex) {
        self.type = type.rawValue; bytes = (0..<4).map { UInt8(truncatingIfNeeded: position >> ($0 * 8)) }; self.format = format
    }
    public init(type: UInt8, bytes: [UInt8], format: ZFormat) { self.type = type; self.bytes = bytes; self.format = format }
}
public enum ZParse<T> { case incomplete, invalid, value(T, used: Int) }
/// No payload bytes are included in errors or diagnostics.
public enum ZPacketError: String, Equatable, Sendable {
    case crcMismatch, invalidEscape, invalidChecksumEncoding, packetTooLarge, cancelled
    public var message: String {
        switch self {
        case .crcMismatch: return L10n.text("z_modem_codec.packet_crc_mismatch")
        case .invalidEscape: return L10n.text("z_modem_codec.invalid_packet_escape_sequence")
        case .invalidChecksumEncoding: return L10n.text("z_modem_codec.invalid_packet_crc_encoding")
        case .packetTooLarge: return L10n.text("z_modem_codec.packet_exceeds_the_64_kib_limit")
        case .cancelled: return L10n.text("z_modem_codec.the_remote_host_canceled_the_zmodem_transfer")
        }
    }
}
public enum ZPacketParse {
    case incomplete
    case invalid(ZPacketError)
    case value(bytes: [UInt8], end: ZEnd, used: Int)
}
public enum ZCRC {
    // Immutable lookup tables avoid eight polynomial steps per byte on the UI path.
    private static let table16: [UInt16] = (0..<256).map { value in
        var crc = UInt16(value) << 8
        for _ in 0..<8 { crc = (crc & 0x8000 != 0) ? (crc &<< 1) ^ 0x1021 : crc &<< 1 }
        return crc
    }
    private static let table32: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = (crc & 1 != 0) ? (crc >> 1) ^ 0xedb88320 : crc >> 1 }
        return crc
    }
    public static func crc16(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0
        for byte in bytes { crc = (crc &<< 8) ^ table16[Int((crc >> 8) ^ UInt16(byte))] }
        return crc
    }
    public static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for byte in bytes { crc = (crc >> 8) ^ table32[Int((crc ^ UInt32(byte)) & 0xff)] }
        return ~crc
    }
}
public enum ZCodec {
    public static let cancel = [UInt8](repeating: 0x18, count: 8) + [UInt8](repeating: 8, count: 8)
    public static func crc(_ data: [UInt8], format: ZFormat) -> [UInt8] {
        if format == .binary32 {
            let c = ZCRC.crc32(data); return (0..<4).map { UInt8(truncatingIfNeeded: c >> ($0 * 8)) }
        }
        let c = ZCRC.crc16(data); return [UInt8(c >> 8), UInt8(truncatingIfNeeded: c)]
    }
    public static func escape(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []; out.reserveCapacity(bytes.count + bytes.count / 4)
        for byte in bytes {
            if byte == 0x7f { out += [0x18, 0x6c] }
            else if byte == 0xff { out += [0x18, 0x6d] }
            else if byte & 0x60 == 0 { out += [0x18, byte ^ 0x40] }
            else { out.append(byte) }
        }
        return out
    }
    public static func header(_ h: ZHeader) -> [UInt8] {
        let raw = [h.type] + h.bytes
        let all = raw + crc(raw, format: h.format)
        if h.format == .hex {
            let hex = Array("0123456789abcdef".utf8)
            var out: [UInt8] = [42, 42, 24, 66]
            for b in all { out += [hex[Int(b >> 4)], hex[Int(b & 15)]] }
            out += [13, 10]
            if h.type != ZFrame.ack.rawValue && h.type != ZFrame.fin.rawValue { out.append(17) }
            return out
        }
        return [42, 24, h.format.rawValue] + escape(all)
    }
    public static func packet(_ data: [UInt8], end: ZEnd, format: ZFormat) -> [UInt8] {
        escape(data) + [24, end.rawValue] + escape(crc(data + [end.rawValue], format: format))
    }
    static func isFlow(_ b: UInt8) -> Bool { [UInt8(17), 19, 145, 147].contains(b) }
    private static func unescape(_ input: [UInt8], from start: Int, count: Int) -> ZParse<[UInt8]> {
        var i = start, out: [UInt8] = []
        while out.count < count {
            guard i < input.count else { return .incomplete }
            let b = input[i]; i += 1
            if isFlow(b) { continue }
            if b != 24 { out.append(b); continue }
            while i < input.count && isFlow(input[i]) { i += 1 }
            guard i < input.count else { return .incomplete }
            let next = input[i]; i += 1
            if next == 108 { out.append(127) }
            else if next == 109 { out.append(255) }
            else if next & 0x60 == 0x40 { out.append(next ^ 0x40) }
            else { return .invalid }
        }
        return .value(out, used: i - start)
    }
    public static func parseHeader(_ input: [UInt8]) -> ZParse<ZHeader> {
        guard !input.isEmpty else { return .incomplete }
        guard input[0] == 42 else { return .invalid }
        var i = 0, pads = 0
        while i < input.count {
            if isFlow(input[i]) { i += 1; continue }
            guard input[i] == 42 else { break }
            i += 1; pads += 1
            if pads > 8 { return .invalid }
        }
        guard i < input.count else { return .incomplete }
        guard input[i] == 24 else { return .invalid }
        i += 1
        while i < input.count && isFlow(input[i]) { i += 1 }
        guard i < input.count else { return .incomplete }
        guard let format = ZFormat(rawValue: input[i]) else { return .invalid }
        i += 1
        let raw: [UInt8]
        if format == .hex {
            var digits: [UInt8] = []
            while digits.count < 14 {
                guard i < input.count else { return .incomplete }
                let c = input[i] & 0x7f; i += 1
                if isFlow(c) { continue }
                if (48...57).contains(c) { digits.append(c - 48) }
                else if (97...102).contains(c) { digits.append(c - 87) }
                else if (65...70).contains(c) { digits.append(c - 55) }
                else { return .invalid }
            }
            raw = stride(from: 0, to: 14, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
            while i < input.count && isFlow(input[i]) { i += 1 }
            guard i < input.count else { return .incomplete }
            if input[i] & 0x7f == 13 {
                i += 1
                while i < input.count && isFlow(input[i]) { i += 1 }
                guard i < input.count else { return .incomplete }
                guard input[i] & 0x7f == 10 else { return .invalid }; i += 1
            } else if input[i] & 0x7f == 10 { i += 1 }
            else { return .invalid }
            // XON is optional; a split XON is ignored by the next header scan.
            if i < input.count && isFlow(input[i]) { i += 1 }
        } else {
            switch unescape(input, from: i, count: format == .binary32 ? 9 : 7) {
            case .incomplete: return .incomplete
            case .invalid: return .invalid
            case let .value(bytes, used): raw = bytes; i += used
            }
        }
        guard Array(raw.dropFirst(5)) == crc(Array(raw.prefix(5)), format: format) else { return .invalid }
        return .value(ZHeader(type: raw[0], bytes: Array(raw[1..<5]), format: format), used: i)
    }
    /// Compatibility wrapper for existing callers; the engine uses the detailed result.
    public static func parsePacket(_ input: [UInt8], format: ZFormat) -> ZParse<(bytes: [UInt8], end: ZEnd)> {
        switch parsePacketDetailed(input, format: format) {
        case .incomplete: return .incomplete
        case .invalid: return .invalid
        case let .value(bytes, end, used): return .value((bytes, end), used: used)
        }
    }
    public static func parsePacketDetailed(_ input: [UInt8], format: ZFormat) -> ZPacketParse {
        var i = 0, out: [UInt8] = []
        out.reserveCapacity(min(input.count, TransferLimits.packetBytes))
        while i < input.count {
            let b = input[i]; i += 1
            if isFlow(b) { continue }
            if b != 24 { out.append(b) }
            else {
                let escapeStart = i - 1
                while i < input.count && isFlow(input[i]) { i += 1 }
                guard i < input.count else { return .incomplete }
                let next = input[i]; i += 1
                if next == 24 {
                    let cans = input[escapeStart...].prefix(while: { $0 == 24 }).count
                    if cans >= 5 { return .invalid(.cancelled) }
                    if escapeStart + cans == input.count { return .incomplete }
                    return .invalid(.invalidEscape)
                }
                if let end = ZEnd(rawValue: next) {
                    switch unescape(input, from: i, count: format == .binary32 ? 4 : 2) {
                    case .incomplete: return .incomplete
                    case .invalid:
                        if input[i...].prefix(5).count == 5 && input[i...].prefix(5).allSatisfy({ $0 == 24 }) {
                            return .invalid(.cancelled)
                        }
                        return .invalid(.invalidChecksumEncoding)
                    case let .value(checksum, used):
                        guard checksum == crc(out + [next], format: format) else { return .invalid(.crcMismatch) }
                        return .value(bytes: out, end: end, used: i + used)
                    }
                }
                if next == 108 { out.append(127) }
                else if next == 109 { out.append(255) }
                else if next & 0x60 == 0x40 { out.append(next ^ 0x40) }
                else { return .invalid(.invalidEscape) }
            }
            if out.count > TransferLimits.packetBytes { return .invalid(.packetTooLarge) }
        }
        return .incomplete
    }
}
