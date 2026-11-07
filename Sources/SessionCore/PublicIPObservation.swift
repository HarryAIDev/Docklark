import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct PublicIPObservation: Equatable, Sendable {
    public let address: String
    public let locationSummary: String?
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 4096, let raw = String(data: data, encoding: .utf8) else { throw ResourceMonitorError.invalidSample }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func valid(_ value: String) -> Bool {
            var ipv4 = in_addr(), ipv6 = in6_addr()
            return value.withCString { inet_pton(AF_INET, $0, &ipv4) == 1 || inet_pton(AF_INET6, $0, &ipv6) == 1 }
        }
        if valid(text) { return Self(address: text, locationSummary: nil) }
        guard text.hasPrefix("当前 IP："), !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let expression = try? NSRegularExpression(pattern: #"[0-9]{1,3}(?:\.[0-9]{1,3}){3}"#),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { throw ResourceMonitorError.invalidSample }
        let ip = String(text[range]); guard valid(ip) else { throw ResourceMonitorError.invalidSample }
        return Self(address: ip, locationSummary: String(text.prefix(512)))
    }
}
