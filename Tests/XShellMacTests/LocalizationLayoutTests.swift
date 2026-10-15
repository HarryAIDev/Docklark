import AppKit
import XCTest
import SessionCore
@testable import XShellMac

@MainActor
final class LocalizationLayoutTests: XCTestCase {
    private func capture(_ window: NSWindow?, name: String) throws {
        guard let window, let view = window.contentView else { return }
        window.makeKeyAndOrderFront(nil); view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        guard let path = ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"] else { return }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testLocalizedWindowsAndAuthenticationPromptsFitTheirControls() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        store.upsert(ConnectionProfile(name: "生产服务器", host: "example.invalid", username: "demo"))
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: RecentConnectionsStore(persists: false))
        defer { workspace.window?.close() }
        let appearance = AppearanceSettings()
        let menus = WorkspaceMenuController(appearance: appearance, store: store, windows: { [weak workspace] in workspace.map { [$0] } ?? [] },
            newWindow: {}, manageConnections: {}, manageCommands: {}, showHelp: {}, showAbout: {})
        menus.installMenuRow(in: workspace)
        try capture(workspace.window, name: "workspace")

        let editor = ConnectionEditorController(groups: ["默认", "生产/数据库"])
        defer { editor.window?.close() }
        try capture(editor.window, name: "connection")
        let page = try XCTUnwrap(editor.categoryTabs.selectedTabViewItem?.view)
        for button in descendants(page).compactMap({ $0 as? ActionButton }) {
            XCTAssertGreaterThanOrEqual(button.bounds.width + 1, button.intrinsicContentSize.width, button.title)
        }
        for index in 0..<editor.categoryPicker.segmentCount {
            let title = try XCTUnwrap(editor.categoryPicker.label(forSegment: index))
            XCTAssertGreaterThan(editor.categoryPicker.width(forSegment: index), (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width)
        }

        let manager = CatalogManagerController(kind: .connections, store: store)
        defer { manager.window?.close() }; manager.reload()
        try capture(manager.window, name: "connections")
        let keys = SSHKeyManagerController(library: SSHKeyLibrary(directory: directory.appendingPathComponent("keys")))
        defer { keys.window?.close() }
        try capture(keys.window, name: "keys")
        let finder = TerminalSearchController(workspace: workspace)
        defer { finder.window?.close() }
        try capture(finder.window, name: "find")
        let transfer = TransferWindowController(sessionName: { "生产服务器" })
        var state = TransferPresentation(); state.consume(.started(upload: true), at: 0)
        state.consume(.progress(name: "update.tar.gz", bytes: 500_000, total: 1_000_000), at: 1)
        transfer.update(state); try capture(transfer.window, name: "transfer")
        state.consume(.completed(files: 1, skipped: 0), at: 2); transfer.update(state); transfer.window?.close()
        let sftp = SFTPBrowserWindowController(session: OfflineSession())
        defer { sftp.window?.close() }; sftp.showOfflinePreview()
        try capture(sftp.window, name: "sftp")

        let host = SSHAskPass.makeHostConfirmation(prompt: "ED25519 key fingerprint is SHA256:TEST-ONLY.\nAre you sure you want to continue connecting (yes/no)?", endpoint: "demo@example.invalid:22")
        let secret = SSHAskPass.makeSecretPrompt(prompt: "demo@example.invalid's password:", endpoint: "demo@example.invalid:22", field: NSSecureTextField())
        for (name, alert) in [("host-key", host), ("authentication", secret)] {
            alert.layout(); try capture(alert.window, name: name); alert.window.orderOut(nil)
        }
        XCTAssertTrue(host.informativeText.contains("SHA256:TEST-ONLY"))
        XCTAssertTrue(secret.informativeText.contains("demo@example.invalid's password:"))
        let helpText = L10n.text("app_main.the_file_edit_view_tools_tabs_window_and_help", store.file.url.path)
        let help = informationAlert(L10n.text("app_main.docklark_user_guide", "test"), helpText, scrollable: true)
        let scroll = try XCTUnwrap(help.accessoryView as? NSScrollView)
        XCTAssertEqual((scroll.documentView as? NSTextView)?.string, helpText)
        XCTAssertTrue(scroll.hasVerticalScroller)
        help.addButton(withTitle: L10n.text("common.ok")); help.layout()
        try capture(help.window, name: "help"); help.window.orderOut(nil)
        let document = try XCTUnwrap(scroll.documentView as? NSTextView)
        let container = try XCTUnwrap(document.textContainer)
        document.layoutManager?.ensureLayout(for: container)
        let usedHeight = try XCTUnwrap(document.layoutManager).usedRect(for: container).height
        XCTAssertGreaterThanOrEqual(document.bounds.height, usedHeight)
    }

    private final class OfflineSession: SFTPBrowserSession {
        let id = UUID(), inputGeneration = UUID()
        let canOpenSFTP = false
        let endpointLabel = "demo@example.invalid:22"
        let sftpEndpoint: SFTPEndpoint? = nil
        let auxiliaryUnavailableReason: String? = nil
    }
}
