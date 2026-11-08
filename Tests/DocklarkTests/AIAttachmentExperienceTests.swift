import AppKit
import CoreText
import XCTest
import SessionCore
@testable import Docklark

@MainActor
final class AIAttachmentExperienceTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkAttachmentCheck-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func wait(_ predicate: () -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while !predicate(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate())
    }
    func testFileLoaderRedactsTruncatesAndRejectsCredentialSymlink() throws {
        let folder = try directory(), path = folder.appendingPathComponent("notes.txt")
        try Data(("port=7429\npassword=fixture-only\n" + String(repeating: "日志内容\n", count: 20000)).utf8).write(to: path)
        let attachment = try AIAttachmentLoader.load(path)
        XCTAssertEqual(attachment.kind, .text); XCTAssertTrue(attachment.text?.contains("[REDACTED]") == true)
        XCTAssertFalse(attachment.text?.contains("fixture-only") == true); XCTAssertEqual(attachment.truncated, true)
        XCTAssertLessThanOrEqual(attachment.byteCount, 131072)
        let sensitive = folder.appendingPathComponent(".ssh", isDirectory: true); try FileManager.default.createDirectory(at: sensitive, withIntermediateDirectories: true)
        let privateFile = sensitive.appendingPathComponent("id_rsa"); try Data("not a real key".utf8).write(to: privateFile)
        let link = folder.appendingPathComponent("harmless.txt"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: privateFile)
        XCTAssertThrowsError(try AIAttachmentLoader.load(link))
    }
    func testShortPDFTextIsKeptAndBlankPageMarkersDoNotPretendToBeContent() throws {
        let folder = try directory()
        func pdf(_ text: String, pages: Int, name: String) throws -> URL {
            let bytes = NSMutableData(); var box = CGRect(x: 0, y: 0, width: 300, height: 200)
            let consumer = try XCTUnwrap(CGDataConsumer(data: bytes as CFMutableData))
            let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
            for _ in 0..<pages {
                context.beginPDFPage(nil)
                if !text.isEmpty {
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)]))
                    context.textPosition = CGPoint(x: 20, y: 100); CTLineDraw(line, context)
                }
                context.endPDFPage()
            }
            context.closePDF(); let url = folder.appendingPathComponent(name); try (bytes as Data).write(to: url); return url
        }
        let short = try AIAttachmentLoader.load(pdf("ok", pages: 1, name: "short.pdf"))
        XCTAssertTrue(short.text?.contains("ok") == true)
        XCTAssertThrowsError(try AIAttachmentLoader.load(pdf("", pages: 4, name: "blank.pdf")))
    }
    private func fixture() async throws -> (AIAssistantController, SessionWindowController, AIStore, ControlledAITransport, NSWindow) {
        _ = NSApplication.shared
        let folder = try directory(), store = AIStore(directory: folder.appendingPathComponent("AI"), vault: TestAIVault())
        var first = AIProviderConfiguration(name: "OpenAI", kind: .openAIChat); first.brandID = "openai"; first.model = "gpt-6.1-terra"; first.enabledModels = [first.model]
        var second = AIProviderConfiguration(name: "Kimi", kind: .openAIChat); second.brandID = "kimi"; second.model = "kimi-k3"; second.enabledModels = [second.model]
        try await store.save(first, credentials: .init(apiKey: "fixture"), makeDefault: true)
        try await store.save(second, credentials: .init(apiKey: "fixture"), makeDefault: false)
        let workspace = SessionWindowController(store: CatalogStore(url: folder.appendingPathComponent("catalog.json")), allowsConnections: false, recents: RecentConnectionsStore(persists: false), showsStartPage: false)
        let transport = ControlledAITransport(), controller = AIAssistantController(workspace: workspace, store: store, client: AIClient(transport: transport))
        controller.model.follow(.init(target: nil, profileID: nil, endpoint: "local:macOS", title: "附件验收", context: ""))
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 440, height: 760), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller; window.makeKeyAndOrderFront(nil)
        return (controller, workspace, store, transport, window)
    }
    func testProviderMenuUsesGroupsAndOnlyLogoAndModelInComposer() async throws {
        let (controller, workspace, _, _, window) = try await fixture()
        defer { controller.stop(); window.close(); workspace.close() }
        let menu = try XCTUnwrap(controller.providerPicker.menu)
        for name in ["OpenAI", "Kimi"] { XCTAssertEqual(menu.items.first { $0.title == name }?.isEnabled, false) }
        XCTAssertTrue(menu.items.contains { $0.title == "kimi-k3" && $0.representedObject != nil })
        XCTAssertFalse(menu.items.contains { $0.title.hasPrefix("OpenAI ·") || $0.title.hasPrefix("Kimi ·") })
        let cell = try XCTUnwrap(controller.providerPicker.cell as? NSPopUpButtonCell)
        XCTAssertEqual(cell.menuItem?.title, "gpt-6.1-terra"); XCTAssertNotNil(cell.menuItem?.image)
        controller.providerPicker.selectItem(withTitle: "kimi-k3")
        NSApp.sendAction(try XCTUnwrap(controller.providerPicker.action), to: controller, from: controller.providerPicker)
        try await wait { controller.model.provider?.model == "kimi-k3" }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(cell.menuItem?.title, "kimi-k3"); XCTAssertNotNil(cell.menuItem?.image)
        await controller.model.flush()
    }
    func testFileAttachmentSurvivesDraftAndIsEncryptedWithHistory() async throws {
        let (controller, workspace, store, transport, window) = try await fixture()
        defer { controller.stop(); window.close(); workspace.close() }
        let file = store.directory.deletingLastPathComponent().appendingPathComponent("fixture.txt")
        try Data("ATTACHMENT_MARKER_7429".utf8).write(to: file)
        controller.addFiles([file])
        try await wait { descendants(controller.view).contains { $0.identifier?.rawValue.hasPrefix("Docklark.AI.Attachment.") == true } }
        controller.input.replaceDraft(with: "读取所附文件")
        controller.input.onSubmit?()
        try await wait { transport.count == 1 }
        let body = String(decoding: try XCTUnwrap(transport.lastRequest?.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("ATTACHMENT_MARKER_7429")); XCTAssertEqual(controller.model.active?.messages.first?.attachments?.count, 1)
        try transport.complete(); try await wait { !controller.model.isGenerating }; await controller.model.flush()
        let conversation = try XCTUnwrap(controller.model.active)
        let historyDirectory = await store.history.directory
        let bytes = try Data(contentsOf: historyDirectory.appendingPathComponent(conversation.id.uuidString + ".chat"))
        XCTAssertNil(bytes.range(of: Data("ATTACHMENT_MARKER_7429".utf8)))
        let restored = try await store.history.load(conversation.id)
        XCTAssertEqual(restored.messages.first?.attachments?.first?.text, "ATTACHMENT_MARKER_7429")
    }
    func testFileDropEnqueuesAttachmentWithoutSendingQuestion() async throws {
        let (controller, workspace, store, transport, window) = try await fixture()
        defer { controller.stop(); window.close(); workspace.close() }
        let url = store.directory.deletingLastPathComponent().appendingPathComponent("drop.txt"); try Data("DROP_7429".utf8).write(to: url)
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }; board.writeObjects([url as NSURL])
        let drag = AttachmentDragInfo(board)
        XCTAssertEqual(controller.input.draggingEntered(drag), .copy)
        XCTAssertTrue(controller.input.performDragOperation(drag))
        try await wait { descendants(controller.view).contains { $0.identifier?.rawValue.hasPrefix("Docklark.AI.Attachment.") == true } }
        XCTAssertEqual(transport.count, 0); XCTAssertTrue(controller.model.active?.messages.isEmpty == true)
        await controller.model.flush()
    }
    func testImageOnlyPasteIsEnabledAndUsesAttachmentHandlerWithoutInsertingText() {
        let input = CommandComposerView(); input.isRichText = false
        let original = input.readablePasteboardTypes
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.setData(Data([137, 80, 78, 71]), forType: .png)
        var handled = 0
        input.onAttachmentPaste = { value in handled += 1; return value.data(forType: .png) != nil }
        XCTAssertTrue(input.readablePasteboardTypes.contains(.png)); XCTAssertTrue(input.readablePasteboardTypes.contains(.fileURL))
        XCTAssertTrue(input.readSelection(from: board, type: .png)); XCTAssertEqual(handled, 1); XCTAssertTrue(input.string.isEmpty)
        input.onAttachmentPaste = nil; XCTAssertEqual(input.readablePasteboardTypes, original)
    }
    func testUsageIndicatorShowsActualLatestRequestAndEstimatedDraftSeparately() {
        let view = AIContextUsageView(frame: .zero)
        view.update(.init(tokens: 21500, estimated: false, model: "a"), capacity: 128000, capacityEstimated: false)
        let label = descendants(view).compactMap { $0 as? NSTextField }.first!
        XCTAssertEqual(label.stringValue, "16.8%")
        XCTAssertTrue(view.toolTip?.contains("已用 Token：21500") == true); XCTAssertTrue(view.toolTip?.contains("128000 Token") == true)
        XCTAssertTrue(view.toolTip?.contains("供应商返回的用量") == true)
        view.update(.init(tokens: 22000, model: "b"), capacity: 1_048_576, capacityEstimated: false)
        XCTAssertEqual(label.stringValue, "2.1%")
        XCTAssertTrue(view.toolTip?.contains("已用 Token（预估）：22000") == true); XCTAssertTrue(view.toolTip?.contains("1048576 Token") == true)
    }
}

@MainActor
private final class AttachmentDragInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    init(_ board: NSPasteboard) { draggingPasteboard = board }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
