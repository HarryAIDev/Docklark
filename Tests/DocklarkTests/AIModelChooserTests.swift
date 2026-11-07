import AppKit
import XCTest
import SessionCore
@testable import Docklark

private final class ModelCatalogTransport: AIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncThrowingStream<AIHTTPEvent, Error>.Continuation] = []
    var count: Int { lock.withLock { continuations.count } }
    func events(for request: URLRequest) -> AsyncThrowingStream<AIHTTPEvent, Error> {
        AsyncThrowingStream { continuation in lock.withLock { continuations.append(continuation) } }
    }
    func finish(_ index: Int, models: [String]) throws {
        let continuation = lock.withLock { continuations[index] }
        continuation.yield(.response(status: 200, contentType: "application/json"))
        continuation.yield(.data(try JSONSerialization.data(withJSONObject: ["data": models.map { ["id": $0] }])))
        continuation.finish()
    }
}

@MainActor
final class AIModelChooserTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(3)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition()); if !condition() { throw AIError.incompleteResponse }
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func fixture() async throws -> (AIStore, AIProviderConfiguration, NSWindow) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("model-picker-" + UUID().uuidString)
        let store = AIStore(directory: directory, vault: TestAIVault())
        var provider = AIProviderConfiguration(); provider.model = "gpt-5-mini"
        try await store.save(provider, credentials: .init(apiKey: "fixture"), makeDefault: true)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 520), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.makeKeyAndOrderFront(nil)
        addTeardownBlock { @MainActor in window.close(); try? FileManager.default.removeItem(at: directory) }
        return (store, try XCTUnwrap(store.configuration.providers.first), window)
    }
    func testModelRefreshCompletesWhilePickerRemainsOpenAndSelectionKeepsCredentials() async throws {
        let (store, provider, window) = try await fixture(), transport = ModelCatalogTransport()
        let chooser = AIModelChooser(store: store, client: AIClient(transport: transport))
        addTeardownBlock { @MainActor in chooser.close() }
        var selection: (UUID, String)?
        chooser.choose(provider: provider, window: window) { selection = $0 }
        XCTAssertNotNil(window.attachedSheet, "Picker must remain visible without blocking the caller or MainActor")
        try await wait { transport.count == 1 }
        try transport.finish(0, models: ["gpt-5-mini", "gpt-4.1-mini", "gpt-image-1"])
        try await wait { store.modelIDs(for: provider).contains("gpt-4.1-mini") }
        let sheet = try XCTUnwrap(window.attachedSheet), controls = descendants(try XCTUnwrap(sheet.contentView))
        let combo = try XCTUnwrap(controls.compactMap { $0 as? NSComboBox }.first)
        XCTAssertEqual(combo.numberOfItems, 2)
        combo.stringValue = "gpt-4.1-mini"
        let favorite = try XCTUnwrap(controls.compactMap { $0 as? NSButton }.first { $0.title == "收藏／取消收藏" })
        favorite.performClick(nil)
        XCTAssertEqual(store.modelLibrary.favorites[provider.id.uuidString], ["gpt-4.1-mini"])
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await wait { selection != nil }
        XCTAssertEqual(selection?.0, provider.id); XCTAssertEqual(selection?.1, "gpt-4.1-mini")
        XCTAssertEqual(store.configuration.providers.first?.secretReference, provider.secretReference)
    }
    func testClosingPickerCancelsRequestAndIgnoresLateCatalogResponse() async throws {
        let (store, provider, window) = try await fixture(), transport = ModelCatalogTransport()
        let chooser = AIModelChooser(store: store, client: AIClient(transport: transport))
        var finished = false
        chooser.choose(provider: provider, window: window) { value in XCTAssertNil(value); finished = true }
        try await wait { transport.count == 1 }
        chooser.close(); try transport.finish(0, models: ["late-model"])
        try await wait { finished }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(store.modelIDs(for: provider).contains("late-model"))
    }
}

extension AIModelChooserTests {
    func testInlineModelSearchLoadsWithoutBlockingAndChoosesWithoutNewCredentials() async throws {
        let (store, provider, window) = try await fixture(), transport = ModelCatalogTransport()
        let anchor = NSButton(frame: NSRect(x: 30, y: 30, width: 190, height: 28)); anchor.title = "选择模型"; window.contentView?.addSubview(anchor)
        let chooser = AIModelChooser(store: store, client: AIClient(transport: transport))
        addTeardownBlock { @MainActor in chooser.close() }
        var choice: (UUID, String)?
        chooser.chooseInline(provider: provider, anchor: anchor) { choice = $0 }
        try await wait { transport.count == 1 }
        try transport.finish(0, models: ["gpt-5-mini", "gpt-4.1-mini", "gpt-image-1"])
        try await wait { store.modelIDs(for: provider).contains("gpt-4.1-mini") }
        let controls = NSApp.windows.flatMap { $0.contentView.map(descendants) ?? [] }
        let search = try XCTUnwrap(controls.compactMap { $0 as? NSSearchField }.first { $0.identifier?.rawValue == "Docklark.AI.Models.Search" })
        search.stringValue = "gpt-4.1-mini"; chooser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        let table = try XCTUnwrap(controls.compactMap { $0 as? NSTableView }.first { $0.identifier?.rawValue == "Docklark.AI.Models.List" })
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(search.action), to: search.target, from: search))
        try await wait { choice != nil }
        XCTAssertEqual(choice?.0, provider.id); XCTAssertEqual(choice?.1, "gpt-4.1-mini")
        XCTAssertEqual(store.configuration.providers.first?.secretReference, provider.secretReference)
    }
}
