import Foundation

public struct AIAttachment: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case text, image }
    public var id: UUID
    public var name: String
    public var kind: Kind
    public var text: String?
    public var data: Data?
    public var mimeType: String?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var truncated: Bool?
    public init(name: String, text: String, truncated: Bool = false) {
        id = UUID(); self.name = name; kind = .text; self.text = text; self.truncated = truncated
    }
    public init(name: String, data: Data, mimeType: String, width: Int, height: Int) {
        id = UUID(); self.name = name; kind = .image; self.data = data; self.mimeType = mimeType; pixelWidth = width; pixelHeight = height
    }
    public var byteCount: Int { data?.count ?? text?.utf8.count ?? 0 }
    public var estimatedImageTokens: Int {
        guard kind == .image else { return 0 }
        return 256 + min(8192, ((pixelWidth ?? 1024) + 511) / 512 * (((pixelHeight ?? 1024) + 511) / 512) * 256)
    }
    public func validate() throws {
        guard !name.isEmpty, name.utf8.count <= 512, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw AIError.invalidAttachment }
        if kind == .text {
            guard data == nil, let text, text.utf8.count <= 131072 else { throw AIError.invalidAttachment }
        } else {
            guard text == nil, let data, !data.isEmpty, data.count <= 2 * 1024 * 1024,
                  ["image/png", "image/jpeg", "image/webp"].contains(mimeType ?? ""),
                  let width = pixelWidth, let height = pixelHeight, (1...8192).contains(width), (1...8192).contains(height), width * height <= 25_000_000 else { throw AIError.invalidAttachment }
        }
    }
    public static func validate(_ attachments: [Self]) throws {
        guard attachments.count <= 8, Set(attachments.map(\.id)).count == attachments.count,
              attachments.reduce(0, { $0 + $1.byteCount }) <= 4 * 1024 * 1024 else { throw AIError.invalidAttachment }
        try attachments.forEach { try $0.validate() }
    }
}

public struct AIContextUsageSnapshot: Equatable, Sendable {
    public var tokens: Int
    public var estimated: Bool
    public var model: String
    public init(tokens: Int, estimated: Bool = true, model: String) { self.tokens = max(0, tokens); self.estimated = estimated; self.model = model }
    public static func countLabel(_ value: Int) -> String {
        value < 1000 ? String(value) : value < 1_000_000 ? String(format: "%.1fK", Double(value) / 1000) : String(format: "%.2fM", Double(value) / 1_000_000)
    }
}
