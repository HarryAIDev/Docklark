import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SessionCore

private final class PublisherPages: AIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock(); private var requests: [URLRequest] = []
    var captured: [URLRequest] { lock.withLock { requests } }
    var repeatToken = false
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        let index = lock.withLock { requests.append(request); return requests.count }
        return AsyncThrowingStream { c in
            c.yield(.response(status: 200, contentType: "application/json"))
            var body: [String: Any] = ["publisherModels": [["name": "publishers/google/models/" + (index == 1 ? "gemini-3.8-flash" : "gemini-4-argon")], ["name": "publishers/google/models/veo-3"], ["name": "publishers/google/models/gemini-3.8-live"]]]
            if index == 1 || repeatToken { body["nextPageToken"] = "page+opaque/2" }
            c.yield(.data(try! JSONSerialization.data(withJSONObject: body))); c.finish()
        }
    }
}
final class AICatalogPaginationTests: XCTestCase {
    func testGoogleDirectoryPagesPreserveBearerAndEncodedTokenAndFilterNonChatModels() async throws {
        let transport = PublisherPages(); var provider = AIProviderConfiguration(kind: .gemini)
        provider.baseURL = "https://aiplatform.googleapis.com/v1beta1/projects/test/locations/global/publishers/google"
        var credential = AICredentials(apiKey: "fixture-key"); credential.catalogAccessToken = "fixture-oauth"
        let list = try await AIClient(transport: transport).modelCatalog(provider: provider, credentials: credential)
        XCTAssertEqual(list.map(\.id), ["gemini-3.8-flash", "gemini-4-argon"])
        XCTAssertEqual(transport.captured.count, 2)
        XCTAssertTrue(transport.captured[1].url?.absoluteString.contains("page%2Bopaque") == true)
        for request in transport.captured { XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-oauth"); XCTAssertNil(request.value(forHTTPHeaderField: "x-goog-api-key")) }
    }
    func testRepeatedPageTokenFailsInsteadOfLoopingOrClaimingCompleteCatalog() async throws {
        let transport = PublisherPages(); transport.repeatToken = true
        var provider = AIProviderConfiguration(kind: .gemini); provider.baseURL = "https://aiplatform.googleapis.com/v1beta1/publishers/google"
        var credential = AICredentials(); credential.catalogAccessToken = "fixture-oauth"
        do { _ = try await AIClient(transport: transport).modelCatalog(provider: provider, credentials: credential); XCTFail("Repeated cursor must fail") }
        catch { XCTAssertEqual(error as? AIError, .invalidResponse) }
        XCTAssertEqual(transport.captured.count, 2)
    }
}
