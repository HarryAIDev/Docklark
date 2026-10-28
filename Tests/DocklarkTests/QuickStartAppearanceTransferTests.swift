import AppKit
import XCTest
import SessionCore
@testable import SwiftTerm
@testable import Docklark

@MainActor
final class QuickStartAppearanceTransferTests: XCTestCase {
    private func workspace(showsStartPage: Bool = true, opacity: WindowOpacitySettings = .shared) throws -> SessionWindowController {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), showsStartPage: showsStartPage, opacity: opacity)
        workspace.showWindow(nil)
        addTeardownBlock { @MainActor in workspace.window?.close(); try? FileManager.default.removeItem(at: directory) }
        return workspace
    }
    private func defaults() -> UserDefaults {
        let name = "DocklarkHomeTests-\(UUID())", result = UserDefaults(suiteName: name)!
        addTeardownBlock { result.removePersistentDomain(forName: name) }; return result
    }
    private func settle(_ window: NSWindow?) async throws {
        window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(180))
        window?.contentView?.layoutSubtreeIfNeeded()
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func capture(_ window: NSWindow?, name: String) throws {
        guard let directory = UITestEvidence.directory, let root = window?.contentView else { return }
        for terminal in descendants(root).compactMap({ $0 as? TerminalView }) { terminal.frameTick() }
        root.displayIfNeeded()
        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
    }
    func testHomeConnectionReplacementClosingAndTemporaryAddress() async throws {
        let workspace = try workspace()
        let first = try XCTUnwrap(workspace.selectedTabID)
        XCTAssertNotNil(workspace.tab(first)?.home); XCTAssertTrue(workspace.sessions.isEmpty)
        workspace.addHomeTab()
        XCTAssertEqual(workspace.layout.tabs.count, 2)
        let home = try XCTUnwrap(workspace.selectedTabID.flatMap { workspace.tab($0)?.home })
        home.addressField.stringValue = "ssh://test@[2001:db8::1]:2222"; home.connectInput()
        XCTAssertEqual(workspace.layout.tabs.count, 2); XCTAssertEqual(workspace.sessions.count, 1)
        XCTAssertEqual(workspace.selected?.configuration.host, "2001:db8::1")
        XCTAssertEqual(workspace.selected?.profile.authenticationMethod, .password)
        XCTAssertTrue(workspace.store.value.connections.isEmpty); XCTAssertFalse(workspace.hasRunningSession)
        let session = try XCTUnwrap(workspace.selected)
        workspace.select(first); workspace.select(session.id)
        XCTAssertTrue(workspace.selected === session)
        workspace.closeSelected(); XCTAssertEqual(workspace.selectedTabID, first)
        workspace.closeSelected()
        XCTAssertEqual(workspace.layout.tabs.count, 1); XCTAssertTrue(workspace.sessions.isEmpty)
        let new = try XCTUnwrap(workspace.selectedTabID.flatMap { workspace.tab($0)?.home })
        new.requestUsername = { _ in "filled-user" }; new.addressField.stringValue = "other.invalid"; new.connectInput()
        XCTAssertEqual(workspace.selected?.configuration.username, "filled-user")
        try await settle(workspace.window)
        XCTAssertFalse(descendants(workspace.window!.contentView!).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("拖拽文件到此终端上传") })
    }
    func testHomeDragSplitAndCrossWindowMoveRetainInput() async throws {
        let source = try workspace(), target = try workspace(showsStartPage: false)
        let first = try XCTUnwrap(source.selectedTabID)
        let home = try XCTUnwrap(source.tab(first)?.home); home.addressField.stringValue = "draft@server.invalid"
        source.addHomeTab(); try await settle(source.window)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(first, from: source, to: source, pane: source.layout.activePane, edge: .right))
        XCTAssertEqual(source.layout.panes.count, 2)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(first, from: source, to: target, pane: target.layout.activePane))
        XCTAssertTrue(target.tab(first)?.home === home); XCTAssertTrue(home.workspace === target)
        XCTAssertEqual(home.addressField.stringValue, "draft@server.invalid")
        XCTAssertEqual(source.layout.tabs.count, 1); XCTAssertTrue(source.window!.isVisible)
        let last = try XCTUnwrap(source.selectedTabID)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(last, from: source, to: target, pane: target.layout.activePane))
        XCTAssertFalse(source.window!.isVisible); XCTAssertEqual(target.layout.tabs.count, 2)
    }
    func testRecentPersistenceAndSavedProfileReload() throws {
        let defaults = defaults(), history = RecentConnectionsStore(defaults: defaults)
        let workspace = try workspace()
        let profile = ConnectionProfile(name: "连接", host: "example.invalid", username: "u")
        XCTAssertTrue(workspace.store.upsert(profile))
        history.record(profile, catalog: workspace.store.value)
        XCTAssertEqual(RecentConnectionsStore(defaults: defaults).value.entries, [.saved(profile.id)])
        XCTAssertTrue(workspace.store.modify { $0.connections.removeAll() })
        history.reconcile(with: workspace.store.value)
        XCTAssertTrue(RecentConnectionsStore(defaults: defaults).value.entries.isEmpty)
    }
    func testIndependentColorsLiveProfileOverridesAndBufferPreservation() async throws {
        // Compare palette colors independently of the workspace's default glass opacity.
        let opacity = WindowOpacitySettings(defaults: defaults(), reduceTransparency: { false })
        opacity.set(enabled: false, percent: 100)
        let workspace = try workspace(opacity: opacity); workspace.window?.appearance = NSAppearance(named: .aqua)
        let colorDefaults = defaults(), colors = TerminalColorSettings(defaults: colorDefaults)
        XCTAssertEqual(colors.scheme, .dark)
        var profile = ConnectionProfile(name: "颜色示例", host: "example.invalid", username: "u")
        XCTAssertTrue(workspace.store.upsert(profile)); workspace.open(profile, startImmediately: false)
        let session = try XCTUnwrap(workspace.selected), terminal = session.terminal
        terminal.colorSettings = colors; terminal.suspendsRenderingWhenNotVisible = false
        terminal.feed(text: "DOCKLARK · OFFLINE UI TEST\r\n\r\n浅色界面，终端独立黑底\r\n\u{1b}[32mANSI green\u{1b}[0m   \u{1b}[36m中文输出\u{1b}[0m\r\n$ ")
        try await settle(workspace.window)
        let before = terminal.getBufferAsData()
        XCTAssertEqual(terminal.nativeBackgroundColor.usingColorSpace(.sRGB), NSColor.black.usingColorSpace(.sRGB))
        try capture(workspace.window, name: "home-feature-light-ui-black-terminal.png")
        workspace.window?.appearance = NSAppearance(named: .darkAqua); try await settle(workspace.window)
        XCTAssertEqual(terminal.nativeBackgroundColor.usingColorSpace(.sRGB), NSColor.black.usingColorSpace(.sRGB))
        colors.apply(.light); XCTAssertEqual(terminal.nativeBackgroundColor.usingColorSpace(.sRGB), NSColor.white.usingColorSpace(.sRGB))
        XCTAssertEqual(TerminalColorSettings(defaults: colorDefaults).scheme, .light)
        profile.terminalColorScheme = .dark
        XCTAssertTrue(workspace.store.upsert(profile)); workspace.reloadCatalog()
        XCTAssertEqual(terminal.nativeBackgroundColor.usingColorSpace(.sRGB), NSColor.black.usingColorSpace(.sRGB))
        colors.apply(.system); XCTAssertEqual(terminal.nativeBackgroundColor.usingColorSpace(.sRGB), NSColor.black.usingColorSpace(.sRGB))
        profile.terminalColorScheme = nil
        XCTAssertTrue(workspace.store.upsert(profile)); workspace.reloadCatalog()
        workspace.window?.appearance = NSAppearance(named: .aqua); try await settle(workspace.window)
        XCTAssertEqual(terminal.nativeBackgroundColor.usingColorSpace(.sRGB), NSColor.white.usingColorSpace(.sRGB))
        XCTAssertEqual(terminal.getBufferAsData(), before); XCTAssertTrue(workspace.selected === session)
        profile.terminalColorScheme = .dark
        XCTAssertTrue(workspace.store.upsert(profile)); workspace.reloadCatalog()
        var lightProfile = profile; lightProfile.id = UUID(); lightProfile.name = "浅色连接"; lightProfile.terminalColorScheme = .light
        workspace.open(lightProfile, startImmediately: false)
        let light = try XCTUnwrap(workspace.selected)
        light.terminal.suspendsRenderingWhenNotVisible = false; light.terminal.feed(text: "OFFLINE UI TEST\r\n此连接单独使用浅色\r\n$ ")
        XCTAssertTrue(SessionMoveCoordinator.shared.move(light.id, from: workspace, to: workspace, pane: workspace.layout.activePane, edge: .right))
        try await settle(workspace.window)
        XCTAssertEqual(session.terminal.nativeBackgroundColor.usingColorSpace(.sRGB), NSColor.black.usingColorSpace(.sRGB)); XCTAssertEqual(light.terminal.nativeBackgroundColor.usingColorSpace(.sRGB), NSColor.white.usingColorSpace(.sRGB))
        try capture(workspace.window, name: "home-feature-connection-colors.png")
    }
    func testUnreadableCatalogDoesNotEraseRecentSavedConnections() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("catalog.json")
        try Data("broken catalog".utf8).write(to: url)
        var catalog = Catalog(); let profile = ConnectionProfile(name: "历史", host: "example.invalid", username: "u")
        catalog.connections = [profile]
        let history = RecentConnectionsStore(persists: false); history.record(profile, catalog: catalog)
        let store = CatalogStore(url: url)
        XCTAssertNotNil(store.loadError)
        let workspace = SessionWindowController(store: store, allowsConnections: false, recents: history)
        defer { workspace.window?.close() }
        workspace.reloadCatalog(); XCTAssertEqual(history.value.entries, [.saved(profile.id)])
    }
    func testHomeResponsiveLayoutAndScreenshot() async throws {
        let workspace = try workspace(); workspace.window?.appearance = NSAppearance(named: .aqua)
        for (index, name) in ["开发服务器", "JumpServer 堡垒机", "日志中心", "测试环境", "编译机", "运维入口", "数据库", "文件服务", "监控平台", "备用连接"].enumerated() {
            XCTAssertTrue(workspace.store.upsert(ConnectionProfile(name: name, host: "host\(index).invalid", username: "demo")))
        }
        workspace.reloadCatalog(); try await settle(workspace.window)
        let home = try XCTUnwrap(workspace.selectedTabID.flatMap { workspace.tab($0)?.home })
        XCTAssertGreaterThan(home.addressField.bounds.width, 400)
        try capture(workspace.window, name: "home-feature-quick-start.png")
        let first = home.id; workspace.addHomeTab(); try await settle(workspace.window)
        XCTAssertTrue(SessionMoveCoordinator.shared.move(first, from: workspace, to: workspace, pane: workspace.layout.activePane, edge: .right))
        try await settle(workspace.window)
        for pane in workspace.panes.values {
            let home = try XCTUnwrap(pane.state?.selected.flatMap { workspace.tab($0)?.home })
            XCTAssertGreaterThan(home.addressField.bounds.width, 200)
            XCTAssertLessThan(home.addressField.bounds.width, pane.view.bounds.width)
            XCTAssertFalse(home.addressField.hasAmbiguousLayout)
        }
        try capture(workspace.window, name: "home-feature-home-split.png")
    }
    func testTransferWindowsCancellationAutoCloseWarningsAndScreenshots() async throws {
        _ = NSApplication.shared
        let defaults = defaults()
        let upload = TransferWindowController(sessionName: { "上传会话 · 离线预览" }, defaults: defaults)
        let download = TransferWindowController(sessionName: { "下载会话 · 离线预览" }, defaults: defaults)
        defer { upload.window?.close(); download.window?.close() }
        XCTAssertFalse(upload.window is NSPanel); XCTAssertEqual(upload.window?.level, .normal)
        XCTAssertEqual(upload.autoClose.state, .on)
        var sending = TransferPresentation(), receiving = TransferPresentation()
        sending.consume(.started(upload: true), at: 0)
        sending.beginFile(name: "update-package.tar.gz", size: 240_000_000, at: 0)
        sending.localDirectory = FileManager.default.temporaryDirectory
        sending.consume(.progress(name: "update-package.tar.gz", bytes: 72_000_000, total: 240_000_000), at: 4)
        upload.update(sending)
        receiving.consume(.started(upload: false), at: 0)
        receiving.beginFile(name: "server-logs.tar.gz", size: 120_000_000, at: 0)
        receiving.localDirectory = FileManager.default.temporaryDirectory
        receiving.consume(.progress(name: "server-logs.tar.gz", bytes: 30_000_000, total: 120_000_000), at: 3)
        download.update(receiving)
        try await settle(upload.window); try await settle(download.window)
        try capture(upload.window, name: "home-feature-upload-window.png")
        try capture(download.window, name: "home-feature-download-window.png")
        var decisions = 0
        upload.onCancel = { decisions += 1; return false }
        upload.window?.performClose(nil)
        XCTAssertEqual(decisions, 1); XCTAssertTrue(upload.window!.isVisible); XCTAssertTrue(upload.snapshot.isActive)
        upload.onCancel = {
            decisions += 1; sending.cancel(); sending.consume(.failed("用户取消了传输"), at: 5); upload.update(sending); return true
        }
        upload.window?.performClose(nil)
        XCTAssertEqual(decisions, 2); XCTAssertEqual(upload.snapshot.phase, .cancelled)
        XCTAssertFalse(upload.window!.isVisible)
        XCTAssertTrue(download.snapshot.isActive)
        receiving.consume(.completed(files: 1, skipped: 0), at: 6)
        download.update(receiving)
        receiving.consume(.completionNotice("文件完整保存，远端结束确认不完整。"), at: 6)
        download.update(receiving); try await settle(download.window)
        XCTAssertTrue(download.window!.isVisible)
        sending.consume(.started(upload: true), at: 10); upload.update(sending)
        sending.consume(.completed(files: 1, skipped: 0), at: 11); upload.update(sending)
        try await settle(upload.window)
        XCTAssertFalse(upload.window!.isVisible); XCTAssertEqual(decisions, 2, "Automatic completion must not invoke cancellation")
        upload.onCancel = nil
        download.autoClose.performClick(nil)
        XCTAssertFalse(defaults.bool(forKey: "Docklark.Transfer.AutoClose"))
    }
    func testDownloadAtFullProgressWaitsForValidatedEndBeforeClosing() async throws {
        _ = NSApplication.shared
        let controller = TransferWindowController(sessionName: { "JumpServer · 离线验收" }, defaults: defaults())
        defer { controller.onCancel = nil; controller.window?.close() }
        if UITestEvidence.directory != nil {
            controller.window?.appearance = NSAppearance(named: .aqua)
            controller.window?.contentView?.wantsLayer = true
            controller.window?.contentView?.layer?.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
        }
        var state = TransferPresentation()
        state.consume(.started(upload: false), at: 0)
        state.beginFile(name: "server-logs.tar.gz", size: 1_133_600, at: 0)
        state.consume(.progress(name: state.filename, bytes: 1_133_600, total: 1_133_600), at: 1)
        state.consume(.stage(.waitingForFileEnd), at: 1); state.tick(at: 7)
        controller.update(state); try await settle(controller.window)
        XCTAssertEqual(controller.percentage.stringValue, "100.0%")
        XCTAssertEqual(controller.snapshot.phase, .confirming)
        XCTAssertTrue(controller.window?.isVisible == true)
        XCTAssertEqual(controller.autoClose.state, .on); XCTAssertFalse(controller.snapshot.mayAutoClose)
        let labels = descendants(try XCTUnwrap(controller.window?.contentView)).compactMap { $0 as? NSTextField }
        let status = try XCTUnwrap(labels.first { $0.stringValue == state.statusText })
        XCTAssertGreaterThan(status.bounds.width, 400); XCTAssertGreaterThan(status.bounds.height, 40)
        try capture(controller.window, name: "jumpserver-download-waiting-for-end.png")
    }
}
