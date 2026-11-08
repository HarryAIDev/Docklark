import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct GoogleOAuthClient: Codable, Equatable, Sendable {
    public var clientID: String
    public var clientSecret: String
    public init(clientID: String, clientSecret: String) { self.clientID = clientID; self.clientSecret = clientSecret }
    public init(json: Data) throws {
        guard json.count <= 32768, let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else { throw AIError.oauthUnavailable }
        let body = object["installed"] as? [String: Any] ?? object
        guard let id = body["client_id"] as? String ?? body["clientID"] as? String,
              let secret = body["client_secret"] as? String ?? body["clientSecret"] as? String else { throw AIError.oauthUnavailable }
        self.init(clientID: id, clientSecret: secret); try validate()
    }
    public func validate() throws {
        guard clientID.hasSuffix(".apps.googleusercontent.com"), clientID.utf8.count <= 512, !clientSecret.isEmpty, clientSecret.utf8.count <= 4096,
              !(clientID + clientSecret).unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw AIError.oauthUnavailable }
    }
}

public struct GoogleOAuthToken: Codable, Equatable, Sendable {
    public var clientID: String
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var scope: String
    public init(clientID: String, accessToken: String, refreshToken: String, expiresAt: Date, scope: String) {
        self.clientID = clientID; self.accessToken = accessToken; self.refreshToken = refreshToken; self.expiresAt = expiresAt; self.scope = scope
    }
    public func isValid(at date: Date = Date()) -> Bool { expiresAt.timeIntervalSince(date) > 60 && !accessToken.isEmpty }
}

public enum GoogleOAuthRequests {
    public static let scope = "https://www.googleapis.com/auth/aiplatform"
    private static func validNonce(_ value: String) -> Bool { (43...128).contains(value.count) && value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 95, 46, 126].contains($0) } }
    public static func authorizationURL(client: GoogleOAuthClient, redirectURI: String, state: String, challenge: String) throws -> URL {
        try client.validate()
        guard validNonce(state), validNonce(challenge), let redirect = URLComponents(string: redirectURI), redirect.scheme == "http", redirect.host == "127.0.0.1", redirect.port != nil, redirect.path.hasPrefix("/oauth/callback/") else { throw AIError.oauthUnavailable }
        var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        url.queryItems = ["client_id": client.clientID, "redirect_uri": redirectURI, "response_type": "code", "scope": scope, "state": state,
                          "code_challenge": challenge, "code_challenge_method": "S256", "access_type": "offline", "prompt": "consent"].sorted { $0.key < $1.key }.map { .init(name: $0.key, value: $0.value) }
        return url.url!
    }
    public static func tokenRequest(client: GoogleOAuthClient, code: String, verifier: String, redirectURI: String) throws -> URLRequest {
        guard !code.isEmpty, code.utf8.count <= 4096, validNonce(verifier) else { throw AIError.oauthUnavailable }
        return try request(client: client, fields: ["grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": redirectURI])
    }
    public static func refreshRequest(client: GoogleOAuthClient, token: GoogleOAuthToken) throws -> URLRequest {
        guard client.clientID == token.clientID, !token.refreshToken.isEmpty, token.refreshToken.utf8.count <= 16384 else { throw AIError.oauthUnavailable }
        return try request(client: client, fields: ["grant_type": "refresh_token", "refresh_token": token.refreshToken])
    }
    private static func request(client: GoogleOAuthClient, fields: [String: String]) throws -> URLRequest {
        try client.validate()
        var values = fields; values["client_id"] = client.clientID; values["client_secret"] = client.clientSecret
        var body = URLComponents(); body.queryItems = values.sorted { $0.key < $1.key }.map { .init(name: $0.key, value: $0.value) }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, timeoutInterval: 30)
        request.httpMethod = "POST"; request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data((body.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        return request
    }
}

public struct GoogleOAuthTokenClient: Sendable {
    private let transport: any AIHTTPTransport
    public init(transport: any AIHTTPTransport = URLSessionAITransport()) { self.transport = transport }
    public func exchange(_ request: URLRequest, client: GoogleOAuthClient, previous: GoogleOAuthToken? = nil, now: Date = Date()) async throws -> GoogleOAuthToken {
        var data = Data()
        for try await event in transport.events(for: request) {
            try Task.checkCancellation()
            switch event {
            case .response(let status, _): guard status == 200 else { throw AIError.oauthUnavailable }
            case .data(let part): data.append(part); guard data.count <= 65536 else { throw AIError.oauthUnavailable }
            }
        }
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = body["access_token"] as? String, !access.isEmpty, access.utf8.count <= 16384,
              let expires = body["expires_in"] as? Double, expires > 0, expires <= 86400 else { throw AIError.oauthUnavailable }
        let refresh = body["refresh_token"] as? String ?? previous?.refreshToken ?? ""
        let scope = body["scope"] as? String ?? previous?.scope ?? ""
        guard !refresh.isEmpty, refresh.utf8.count <= 16384, scope.split(separator: " ").contains(Substring(GoogleOAuthRequests.scope)),
              !(access + refresh).unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw AIError.oauthUnavailable }
        return .init(clientID: client.clientID, accessToken: access, refreshToken: refresh, expiresAt: now.addingTimeInterval(expires), scope: scope)
    }
}
