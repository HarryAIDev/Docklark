import Foundation

public struct VNStatPoint: Equatable, Sendable {
    public let label: String
    public let received: UInt64
    public let sent: UInt64
}
public struct VNStatInterface: Equatable, Sendable {
    public let name: String
    public let received: UInt64?
    public let sent: UInt64?
    public let periods: [String: [VNStatPoint]]
    public static func parse(_ data: Data) throws -> [Self] {
        guard data.count <= 1024 * 1024, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let interfaces = object["interfaces"] as? [[String: Any]], interfaces.count <= 128 else { throw ResourceMonitorError.invalidSample }
        let version = object["vnstatversion"] as? String ?? ""
        guard version.hasPrefix("1.") || version.hasPrefix("2.") || String(describing: object["jsonversion"] ?? "") == "2" else { throw ResourceMonitorError.invalidSample }
        let multiplier: UInt64 = version.hasPrefix("1.") ? 1024 : 1
        func unsigned(_ value: Any?) -> UInt64? {
            guard let value else { return nil }
            guard let raw = UInt64(String(describing: value)), raw <= UInt64.max / multiplier else { return nil }
            return raw * multiplier
        }
        return try interfaces.map { record in
            guard let name = (record["name"] ?? record["id"]) as? String, !name.isEmpty, name.utf8.count <= 128, let traffic = record["traffic"] as? [String: Any] else { throw ResourceMonitorError.invalidSample }
            var periods: [String: [VNStatPoint]] = [:]
            for key in ["fiveminute", "hour", "day", "month", "year"] {
                let rows = (traffic[key] ?? traffic[key + "s"]) as? [[String: Any]] ?? []
                periods[key] = try rows.suffix(500).map { row in
                    guard let rx = unsigned(row["rx"]), let tx = unsigned(row["tx"]) else { throw ResourceMonitorError.invalidSample }
                    let date = row["date"] as? [String: Int] ?? [:], time = row["time"] as? [String: Int] ?? [:]
                    var label = date["year"].map(String.init) ?? ""
                    if let month = date["month"] { label += String(format: "-%02d", month) }
                    if let day = date["day"] { label += String(format: "-%02d", day) }
                    if let hour = time["hour"] { label += String(format: " %02d:%02d", hour, time["minute"] ?? time["minutes"] ?? 0) }
                    if label.isEmpty { label = String(describing: row["id"] ?? "记录") }
                    return VNStatPoint(label: label, received: rx, sent: tx)
                }
            }
            let total = traffic["total"] as? [String: Any] ?? [:]
            return Self(name: name, received: unsigned(total["rx"]), sent: unsigned(total["tx"]), periods: periods)
        }
    }
}
