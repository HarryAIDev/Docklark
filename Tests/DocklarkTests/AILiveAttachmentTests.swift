import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AILiveAttachmentTests: XCTestCase {
    private func enabled() throws { try XCTSkipUnless(ProcessInfo.processInfo.environment["DOCKLARK_ATTACHMENTS_LIVE"] == "1", "Opt-in real OAuth and multimodal requests using installed encrypted-vault credentials") }
    private func liveStore() -> AIStore { AIStore(directory: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Docklark/AI")) }
    func testGoogleOAuthDirectoryAndRealRefreshKeepOnlyRequestedModelsEnabled() async throws {
        try enabled(); let store = liveStore()
        let provider = try XCTUnwrap(store.configuration.providers.first { $0.isGoogleCloudGemini })
        let original = try await store.credentials(for: provider)
        let storedToken = try await store.googleToken(for: provider.id)
        var token = try XCTUnwrap(storedToken); XCTAssertEqual(token.scope, GoogleOAuthRequests.scope)
        token.expiresAt = .distantPast; try await store.saveGoogleToken(token, providerID: provider.id)
        let authorized = try await store.catalogCredentials(for: provider)
        XCTAssertNotNil(authorized.catalogAccessToken); XCTAssertEqual(authorized.apiKey, original.apiKey)
        let refreshedToken = try await store.googleToken(for: provider.id)
        let refreshed = try XCTUnwrap(refreshedToken); XCTAssertTrue(refreshed.isValid())
        let list = try await AIClient().modelCatalog(provider: provider, credentials: authorized)
        for name in ["gemini-3.8-flash", "gemini-4-argon"] { XCTAssertTrue(list.contains { $0.id == name }) }
        XCTAssertEqual(Set(provider.enabledModels ?? []), ["gemini-3.8-flash", "gemini-4-argon"])
        print("LIVE_GOOGLE_OAUTH PASS catalog=\(list.count) scope=aiplatform refresh=PASS enabled=2 chat-key-preserved=true")
    }
    func testTextAndImageInputsOnConfiguredVisionModels() async throws {
        try enabled(); _ = NSApplication.shared
        let store = liveStore(), root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/acceptance/Docklark-oauth-attachments-20261108")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let note = root.appendingPathComponent("notes.txt"); try Data("校验码：TEXT_7342\n服务端口：7429\npassword=fixture-must-be-redacted\n".utf8).write(to: note)
        let image = NSImage(size: NSSize(width: 900, height: 260)); image.lockFocus()
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 900, height: 260).fill()
        ("IMAGE_8624" as NSString).draw(at: NSPoint(x: 70, y: 90), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 80, weight: .bold), .foregroundColor: NSColor.black])
        image.unlockFocus()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:])); try png.write(to: root.appendingPathComponent("diagram.png"))
        let files = [try AIAttachmentLoader.load(note), try AIAttachmentLoader.load(root.appendingPathComponent("diagram.png"))]
        XCTAssertFalse(files[0].text?.contains("fixture-must-be-redacted") == true)
        let requested = Set(["gpt-6.1-terra", "kimi-k3", "kimi-k3.1-pro", "deepseek-flash", "gemini-3.8-flash", "gemini-4-argon"])
        var results: [[String: String]] = []
        for provider in store.configuration.providers {
            for name in (provider.enabledModels ?? [provider.model]).filter({ requested.contains($0) }) {
                var value = provider; value.model = name; value.streaming = true; value.timeout = 180
                let credentials = try await store.credentials(for: provider)
                var message = AIMessage(role: .user, text: "请读取两个附件中的校验码，只输出两个校验码，不需要执行命令。"); message.attachments = files
                var text = "", finished = false
                for try await event in AIClient().stream(provider: value, credentials: credentials, messages: [message], system: "Identify the two verification codes from the attached text and image. Do not infer a code from the filename. No tools or external actions.") {
                    if case .text(let part) = event { text += part }; if case .finished(.stop) = event { finished = true }
                }
                guard finished, text.contains("TEXT_7342"), text.contains("IMAGE_8624") else { XCTFail("Attachment content was not verified: \(name)"); throw AIError.incompleteResponse }
                results.append(["model": name, "status": "PASS", "answer": text])
                print("LIVE_ATTACHMENTS PASS model=\(name) text-code=PASS image-code=PASS")
                try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("live-attachments.json"), options: .atomic)
            }
        }
        XCTAssertEqual(results.count, requested.count)
    }
}
