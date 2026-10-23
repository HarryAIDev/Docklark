import CoreFoundation
import Foundation

public struct SFTPTextSnapshot: Sendable, Equatable {
    public static let maximumBytes = 2 * 1024 * 1024
    public let path: SFTPRemotePath
    public let attributes: SFTPAttributes
    public let data: Data
    public let atomicSave: Bool
    public init(path: SFTPRemotePath, attributes: SFTPAttributes, data: Data, atomicSave: Bool) {
        self.path = path; self.attributes = attributes; self.data = data; self.atomicSave = atomicSave
    }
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
