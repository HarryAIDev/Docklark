import CoreFoundation
import Foundation

public struct SFTPTextSnapshot: Sendable, Equatable {
    public let path: SFTPRemotePath
    public let attributes: SFTPAttributes
    public let data: Data
    public let atomicSave: Bool
    public static var gb18030: String.Encoding {
        String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    }
    public func text(encoding: String.Encoding) -> String? {
        guard let value = String(data: data, encoding: encoding), !value.contains("\0"),
            value.data(using: encoding, allowLossyConversion: false) == data
        else { return nil }
        return value
    }
}
