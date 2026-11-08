import AppKit
import Network
import CryptoKit
import Security
import SessionCore

@MainActor
final class GoogleCloudLogin {
    private var listener: NWListener?
    private var continuation: CheckedContinuation<GoogleOAuthToken, Error>?
    private var timeout: Task<Void, Never>?
    private var pending: Result<GoogleOAuthToken, Error>?
    private var handling = false
    private var redirectURI = "", callbackPath = "", state = "", verifier = ""
    private var client: GoogleOAuthClient?
    private let tokenClient: GoogleOAuthTokenClient
    init(tokenClient: GoogleOAuthTokenClient = GoogleOAuthTokenClient()) { self.tokenClient = tokenClient }
    static func nonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw AIError.oauthUnavailable }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    func authorize(client: GoogleOAuthClient, open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) async throws -> GoogleOAuthToken {
        try client.validate(); self.client = client; state = try Self.nonce(); verifier = try Self.nonce()
        callbackPath = "/oauth/callback/" + UUID().uuidString
        let parameters = NWParameters.tcp; parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters); self.listener = listener
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                listener.stateUpdateHandler = { [weak self] event in Task { @MainActor in
                    guard let self, self.continuation != nil else { return }
                    switch event {
                    case .ready:
                        guard let port = listener.port else { self.finish(.failure(AIError.oauthUnavailable)); return }
                        self.redirectURI = "http://127.0.0.1:\(port.rawValue)" + self.callbackPath
                        let challenge = Data(SHA256.hash(data: Data(self.verifier.utf8))).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                        do { open(try GoogleOAuthRequests.authorizationURL(client: client, redirectURI: self.redirectURI, state: self.state, challenge: challenge)) }
                        catch { self.finish(.failure(error)) }
                    case .failed: self.finish(.failure(AIError.oauthUnavailable))
                    default: break
                    }
                } }
                listener.newConnectionHandler = { [weak self] connection in Task { @MainActor in self?.receive(connection) } }
                listener.start(queue: .main)
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(180)); self?.finish(.failure(AIError.oauthUnavailable)) } catch {}
                }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.cancel() } }
    }
    func cancel() { finish(.failure(CancellationError())) }
    private func receive(_ connection: NWConnection, bytes: Data = Data()) {
        if bytes.isEmpty { connection.start(queue: .main) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: max(1, 16384 - bytes.count)) { [weak self] data, _, ended, error in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                var total = bytes; if let data { total.append(data) }
                guard total.count < 16384, error == nil else { connection.cancel(); return }
                guard let request = String(data: total, encoding: .utf8), request.contains("\r\n\r\n") else {
                    if !ended { self.receive(connection, bytes: total) } else { connection.cancel() }; return
                }
                self.handle(request, connection: connection)
            }
        }
    }
    private func handle(_ request: String, connection: NWConnection) {
        let line = request.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
        guard line.count == 3, line[0] == "GET", let path = URLComponents(string: "http://127.0.0.1" + line[1]) else { respond(connection, status: "400 Bad Request", body: "Invalid request"); return }
        if path.path == "/complete", let pending {
            respond(connection, status: "200 OK", body: "<!doctype html><meta charset=utf-8><title>Docklark</title><p>授权处理完成，请返回 Docklark。可以关闭本页面。</p>") { [weak self] in self?.finish(pending) }
            return
        }
        let states = (path.queryItems ?? []).filter { $0.name == "state" }.compactMap(\.value)
        guard path.path == callbackPath, states == [state], !handling else { respond(connection, status: "400 Bad Request", body: "Invalid OAuth state"); return }
        handling = true
        Task { [weak self] in
            guard let self, let client else { connection.cancel(); return }
            do {
                guard !(path.queryItems ?? []).contains(where: { $0.name == "error" }), let code = path.queryItems?.first(where: { $0.name == "code" })?.value else { throw AIError.oauthUnavailable }
                let request = try GoogleOAuthRequests.tokenRequest(client: client, code: code, verifier: verifier, redirectURI: redirectURI)
                let token = try await tokenClient.exchange(request, client: client)
                guard continuation != nil, !Task.isCancelled else { connection.cancel(); return }
                pending = .success(token)
            } catch { pending = .failure(error is CancellationError ? CancellationError() : AIError.oauthUnavailable) }
            // Strip the authorization code from the address bar before showing completion.
            respond(connection, status: "303 See Other", body: "", location: "/complete")
        }
    }
    private func respond(_ connection: NWConnection, status: String, body: String, location: String? = nil, completion: (@MainActor @Sendable () -> Void)? = nil) {
        let data = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n" + (location.map { "Location: \($0)\r\n" } ?? "") + "\r\n"
        connection.send(content: Data(header.utf8) + data, completion: .contentProcessed { _ in
            Task { @MainActor in connection.cancel(); completion?() }
        })
    }
    private func finish(_ result: Result<GoogleOAuthToken, Error>) {
        guard let continuation else { return }; self.continuation = nil
        timeout?.cancel(); timeout = nil; listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil; pending = nil; client = nil; verifier = ""; state = ""
        continuation.resume(with: result)
    }
}

@MainActor
extension AIStore {
    func googleClient(for id: UUID) async throws -> GoogleOAuthClient? {
        guard let bytes = try await readOAuthSecret("google-oauth-client-" + id.uuidString) else { return nil }
        let client = try JSONDecoder().decode(GoogleOAuthClient.self, from: bytes); try client.validate(); return client
    }
    func saveGoogleClient(_ client: GoogleOAuthClient, providerID: UUID) async throws {
        try client.validate(); try await disconnectGoogle(providerID)
        try await writeOAuthSecret(JSONEncoder().encode(client), account: "google-oauth-client-" + providerID.uuidString)
    }
    func saveGoogleToken(_ token: GoogleOAuthToken, providerID: UUID) async throws {
        oauthEpochs[providerID] = UUID(); oauthRefreshTasks[providerID]?.cancel(); oauthRefreshTasks[providerID] = nil
        try await writeOAuthSecret(JSONEncoder().encode(token), account: "google-oauth-session-" + providerID.uuidString)
    }
    func googleToken(for id: UUID) async throws -> GoogleOAuthToken? {
        guard let bytes = try await readOAuthSecret("google-oauth-session-" + id.uuidString) else { return nil }
        return try JSONDecoder().decode(GoogleOAuthToken.self, from: bytes)
    }
    func disconnectGoogle(_ id: UUID, removeClient: Bool = false) async throws {
        oauthEpochs[id] = UUID(); oauthRefreshTasks[id]?.cancel(); oauthRefreshTasks[id] = nil
        try await removeOAuthSecret("google-oauth-session-" + id.uuidString)
        if removeClient { try await removeOAuthSecret("google-oauth-client-" + id.uuidString) }
    }
    func catalogCredentials(for provider: AIProviderConfiguration, fallback: AICredentials? = nil, tokenClient: GoogleOAuthTokenClient = GoogleOAuthTokenClient(), now: Date = Date()) async throws -> AICredentials {
        var credentials: AICredentials
        if let fallback { credentials = fallback } else { credentials = try await self.credentials(for: provider) }
        guard provider.isGoogleCloudGemini else { return credentials }
        let epoch = oauthEpochs[provider.id] ?? UUID(); oauthEpochs[provider.id] = epoch
        guard var token = try await googleToken(for: provider.id), let client = try await googleClient(for: provider.id) else { return credentials }
        guard token.clientID == client.clientID else { throw AIError.oauthUnavailable }
        if !token.isValid(at: now) {
            let task = oauthRefreshTasks[provider.id] ?? Task { try await tokenClient.exchange(GoogleOAuthRequests.refreshRequest(client: client, token: token), client: client, previous: token, now: now) }
            oauthRefreshTasks[provider.id] = task
            do {
                token = try await task.value
                guard oauthEpochs[provider.id] == epoch else { throw CancellationError() }
                try await writeOAuthSecret(JSONEncoder().encode(token), account: "google-oauth-session-" + provider.id.uuidString)
                oauthRefreshTasks[provider.id] = nil
            } catch { if oauthEpochs[provider.id] == epoch { oauthRefreshTasks[provider.id] = nil }; throw error }
        }
        guard oauthEpochs[provider.id] == epoch else { throw CancellationError() }
        credentials.catalogAccessToken = token.accessToken; return credentials
    }
}
