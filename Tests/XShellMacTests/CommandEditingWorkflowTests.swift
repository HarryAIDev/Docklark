import AppKit
import Darwin
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class CommandEditingWorkflowTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func canonical(_ url: URL) throws -> String {
        let pointer = try XCTUnwrap(realpath(url.path, nil)); defer { free(pointer) }
        return String(cString: pointer)
    }
    private func fixture() async throws -> (TerminalFixture, SessionWindowController) {
        let f = try TerminalFixture(); addTeardownBlock { await f.cleanup() }
        try await f.local(); let port = try f.startServer(forceCommand: false, sftp: true)
        try await Task.sleep(for: .milliseconds(200)); f.type(f.connectCommand(port: port))
        try await f.wait { f.session.state == .connected }
        let workspace = SessionWindowController(store: CatalogStore(url: f.directory.appendingPathComponent("catalog.json")), allowsConnections: false, showsStartPage: false)
        var layout = workspace.layout; layout.insert(f.session.id, in: layout.activePane)
        workspace.applyMovedLayout(layout, receiving: .ssh(f.session)); workspace.showWindow(nil)
        workspace.commandController.history.clear()
        workspace.commandController.reportMessage = { _, _ in }
        addTeardownBlock { @MainActor in workspace.commandController.history.clear(); workspace.window?.close() }
        return (f, workspace)
    }
    private func draft(_ value: String, in controller: WorkspaceCommandController) {
        controller.composer.replaceDraft(with: value)
    }
    func testAssistanceShortcutsDoNotInterceptMarkedTextOrExecuteDrafts() throws {
        _ = NSApplication.shared
        let composer = CommandComposerView(frame: NSRect(x: 0, y: 0, width: 500, height: 100))
        let window = NSWindow(contentRect: composer.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = composer; window.makeFirstResponder(composer)
        defer { window.close() }
        var history = 0, completion = 0, submissions = 0
        composer.onHistory = { history += 1 }; composer.onCompletion = { completion += 1 }; composer.onSubmit = { submissions += 1 }
        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            composer.keyDown(with: event)
        }
        for (code, characters, flags) in [(UInt16(15), "r", NSEvent.ModifierFlags.control), (UInt16(48), "\t", NSEvent.ModifierFlags())] {
            composer.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(composer.hasMarkedText())
            try key(code, characters, flags)
            XCTAssertEqual(history, 0); XCTAssertEqual(completion, 0); XCTAssertEqual(submissions, 0)
            composer.unmarkText(); composer.replaceDraft(with: "")
        }
        composer.replaceDraft(with: "echo draft")
        try key(15, "r", .control); try key(48, "\t", [])
        XCTAssertEqual(history, 1); XCTAssertEqual(completion, 1); XCTAssertEqual(submissions, 0)
        XCTAssertEqual(composer.string, "echo draft")
    }
    func testHistoryRecordsOnlySuccessfulManualComposerSubmissionsAndNeverExecutesOnRecall() async throws {
        let (f, workspace) = try await fixture(), controller = workspace.commandController
        draft("printf HISTORY_ONE", in: controller); controller.sendComposer()
        XCTAssertEqual(controller.history.value.entries.map(\.text), ["printf HISTORY_ONE"])
        try await f.wait { f.output.contains("HISTORY_ONE") }
        f.type("printf DIRECT_TERMINAL\r")
        try await f.wait { f.output.contains("DIRECT_TERMINAL") }
        XCTAssertEqual(controller.history.value.entries.count, 1)
        controller.noHistory.state = .on
        draft("printf NO_HISTORY", in: controller); controller.sendComposer()
        controller.noHistory.state = .off
        draft(" printf LEADING_SPACE", in: controller); controller.sendComposer()
        workspace.focusComposer()
        controller.useCommand(.init(name: "Private fixture", text: "printf QUICK_DRAFT", mode: .preview))
        controller.sendComposer()
        XCTAssertEqual(controller.history.value.entries.count, 1)
        let entry = try XCTUnwrap(controller.history.value.entries.first), plan = try XCTUnwrap(controller.currentPlan())
        try await f.wait { f.output.contains("QUICK_DRAFT") }
        let sent = f.session.activity.state.lastSentAt
        controller.loadHistoryEntry(entry, expected: plan)
        XCTAssertEqual(controller.composer.string, entry.text)
        XCTAssertEqual(f.session.activity.state.lastSentAt, sent)
        controller.editHistoryCommand = { initial in var value = initial; value.name = "Saved history"; return value }
        controller.saveHistoryAsQuickCommand(entry)
        XCTAssertEqual(workspace.store.value.commands.first(where: { $0.name == "Saved history" })?.text, entry.text)
        f.session.reconnect()
        controller.sendComposer()
        XCTAssertEqual(controller.history.value.entries.count, 1)
    }
    func testCommandSuggestionOnlyStagesAndRetainsDangerConfirmation() async throws {
        let (f, workspace) = try await fixture(), controller = workspace.commandController
        let command = QuickCommand(name: "Fixture command", text: "printf SUGGESTED", mode: .execute, dangerous: true)
        _ = workspace.store.upsert(command)
        draft("Fixture", in: controller)
        let sent = f.session.activity.state.lastSentAt
        controller.assistance.show(.completion, anchor: controller.composer)
        let row = try XCTUnwrap(controller.assistance.choices.firstIndex { if case .command = $0 { return true }; return false })
        controller.assistance.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        controller.assistance.insertSelection()
        XCTAssertEqual(controller.composer.string, command.text)
        XCTAssertEqual(f.session.activity.state.lastSentAt, sent)
        var confirmations = 0
        controller.approveDelivery = { _, _ in confirmations += 1; return false }
        controller.sendComposer()
        XCTAssertEqual(confirmations, 1); XCTAssertTrue(controller.history.value.entries.isEmpty)
    }
    func testTypingIntoHistorySearchOnlyFiltersUntilExplicitSelection() async throws {
        let (f, workspace) = try await fixture(), controller = workspace.commandController
        controller.history.record("printf FILTERED", targets: [f.session.endpointLabel], dangerous: false, allowed: true)
        controller.history.record("echo OTHER", targets: [f.session.endpointLabel], dangerous: false, allowed: true)
        draft("existing draft", in: controller)
        controller.assistance.show(.history, anchor: controller.composer)
        try await f.wait { controller.assistance.isShown && controller.assistance.search.currentEditor() != nil }
        let fieldEditor = try XCTUnwrap(controller.assistance.search.currentEditor() as? NSTextView)
        fieldEditor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(controller.assistance.control(controller.assistance.search, textView: fieldEditor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertFalse(controller.assistance.control(controller.assistance.search, textView: fieldEditor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertTrue(controller.assistance.isShown); XCTAssertEqual(controller.composer.string, "existing draft")
        fieldEditor.unmarkText(); fieldEditor.selectAll(nil); fieldEditor.insertText("", replacementRange: fieldEditor.selectedRange())
        fieldEditor.insertText("FILTER", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(controller.assistance.isShown)
        XCTAssertEqual(controller.composer.string, "existing draft")
        XCTAssertEqual(controller.assistance.choices.count, 1)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: try XCTUnwrap(fieldEditor.window).windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        fieldEditor.keyDown(with: event)
        XCTAssertFalse(controller.assistance.isShown)
        XCTAssertEqual(controller.composer.string, "printf FILTERED")
    }
    func testRemoteCompletionReadsVerifiedSessionAndQuotesPathWithoutSending() async throws {
        let (f, workspace) = try await fixture(), controller = workspace.commandController
        let directory = f.directory.appendingPathComponent("completion")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let name = "file a' $(literal).txt"; try Data("fixture".utf8).write(to: directory.appendingPathComponent(name))
        draft("cat " + directory.path + "/fi", in: controller)
        let sent = f.session.activity.state.lastSentAt
        controller.assistance.show(.completion, anchor: controller.composer)
        XCTAssertTrue(controller.assistance.choices.isEmpty)
        let read = try XCTUnwrap(descendants(controller.assistance.view).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "Docklark.CommandAssist.ReadPaths" })
        XCTAssertFalse(read.isHidden)
        read.performClick(nil)
        try await f.wait { !controller.assistance.choices.isEmpty }
        controller.assistance.insertSelection()
        XCTAssertEqual(controller.composer.string, "cat " + ShellArgument.quote(try canonical(directory.appendingPathComponent(name))))
        XCTAssertEqual(f.session.activity.state.lastSentAt, sent)
        draft("cat " + directory.path + "/fi", in: controller)
        controller.assistance.show(.completion, anchor: controller.composer)
        f.session.reconnect()
        try await f.wait { f.session.state == .connected }
        XCTAssertFalse(controller.assistance.isShown)
        XCTAssertTrue(controller.composer.string.isEmpty)
    }
    func testDirectoryFollowStatesManualNavigationTransferDeferralFailureRetryAndHostChange() async throws {
        let (f, _) = try await fixture()
        let browser = try XCTUnwrap(SFTPBrowserCoordinator.shared.browser(for: f.session))
        defer { browser.window?.close() }
        let a = f.directory.appendingPathComponent("follow-a"), b = f.directory.appendingPathComponent("follow-b")
        for directory in [a, b] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        let pathA = try canonical(a), pathB = try canonical(b)
        var terminal: URL?
        browser.terminalDirectoryProvider = { terminal }; browser.approveDirectoryFollow = { _, _ in true }
        browser.present(); try await f.wait { browser.verifiedDirectory != nil }
        browser.refreshDirectoryFollow(); XCTAssertEqual(browser.followStatus, .needsIntegration)
        func url(_ host: String, _ path: String) -> URL { var value = URLComponents(); value.scheme = "file"; value.host = host; value.path = path; return value.url! }
        terminal = url("fixture-host", a.path)
        browser.refreshDirectoryFollow(); XCTAssertEqual(browser.followStatus, .disabled)
        let sent = f.session.activity.state.lastSentAt
        browser.setDirectoryFollowEnabled(true)
        try await f.wait { browser.followStatus == .enabled && browser.verifiedDirectory?.display == pathA }
        XCTAssertEqual(f.session.activity.state.lastSentAt, sent)
        browser.remotePane.onNavigate?(b.path)
        try await f.wait { browser.verifiedDirectory?.display == pathB }
        browser.refreshDirectoryFollow(); XCTAssertEqual(browser.followStatus, .waitingForDirectoryChange)
        let source = f.directory.appendingPathComponent("follow-upload.txt"); try Data(repeating: 65, count: 1024 * 1024).write(to: source)
        browser.remotePane.onUpload?([source])
        terminal = url("fixture-host", b.path)
        browser.refreshDirectoryFollow(); XCTAssertEqual(browser.followStatus, .waitingForTransfer)
        try await f.wait { browser.followStatus == .enabled && browser.transferRows.contains { $0.values[2].contains(L10n.text("sftp.job.completed")) } }
        let missing = f.directory.appendingPathComponent("missing")
        terminal = url("fixture-host", missing.path); browser.refreshDirectoryFollow()
        try await f.wait { browser.followStatus == .failed }
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
        browser.retryDirectoryFollow()
        try await f.wait { browser.followStatus == .enabled }
        let last = browser.remotePane.location
        terminal = url("fixture-host", a.path); browser.refreshDirectoryFollow()
        terminal = url("another-host", a.path); browser.refreshDirectoryFollow()
        XCTAssertEqual(browser.followStatus, .hostChanged); XCTAssertEqual(browser.remotePane.location, last)
        try await f.wait { browser.verifiedDirectory == last }
        f.session.close(); browser.refreshDirectoryFollow(); XCTAssertEqual(browser.followStatus, .unavailable)
    }
    func testDirectoryFollowTimerWaitsForHostConfirmationAndRechecksHostAfterDialog() async throws {
        let (f, _) = try await fixture()
        let browser = try XCTUnwrap(SFTPBrowserCoordinator.shared.browser(for: f.session))
        defer { browser.approveDirectoryFollow = nil; browser.window?.close() }
        let path = try canonical(f.directory)
        var components = URLComponents(); components.scheme = "file"; components.host = "fixture-host"; components.path = path
        var terminal = try XCTUnwrap(components.url)
        browser.terminalDirectoryProvider = { terminal }
        browser.present(); try await f.wait { browser.verifiedDirectory != nil }
        browser.approveDirectoryFollow = { _, _ in
            // A real NSAlert keeps the browser's half-second timer running.
            browser.refreshDirectoryFollow()
            XCTAssertEqual(browser.followStatus, .disabled)
            return true
        }
        browser.setDirectoryFollowEnabled(true)
        try await f.wait { browser.followStatus == .enabled && browser.verifiedDirectory?.utf8 == path }
        browser.setDirectoryFollowEnabled(false)
        browser.approveDirectoryFollow = { _, _ in
            components.host = "nested-host"; terminal = components.url!
            browser.refreshDirectoryFollow()
            return true
        }
        browser.setDirectoryFollowEnabled(true)
        XCTAssertEqual(browser.followStatus, .disabled)
        XCTAssertEqual(browser.verifiedDirectory?.utf8, path)
        browser.approveDirectoryFollow = { _, _ in browser.refreshDirectoryFollow(); return false }
        browser.setDirectoryFollowEnabled(true)
        XCTAssertEqual(browser.followStatus, .disabled)
    }
    func testEditorFindLinesDirtyDiffCancelAtomicSaveConflictAndSaveAs() async throws {
        let (f, _) = try await fixture()
        let file = f.directory.appendingPathComponent("editor.txt")
        try Data("first\nsecond\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let generation = f.session.inputGeneration
        let editor = SFTPTextEditorController(endpoint: try XCTUnwrap(f.session.sftpEndpoint), path: SFTPRemotePath(file.path), isCurrent: { f.session.canOpenSFTP && f.session.inputGeneration == generation })
        editor.showWindow(nil); defer { editor.close() }
        try await f.wait { editor.snapshot != nil && !editor.isBusy }
        let root = try XCTUnwrap(editor.window?.contentView)
        root.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(editor.text.enclosingScrollView)
        XCTAssertTrue(editor.text.isAccessibilityElement(), "Text editor must be exposed to assistive technology")
        XCTAssertTrue(scroll.accessibilityChildren()?.contains { ($0 as AnyObject) === editor.text } == true)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 120,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = graphics
        let oversizedDirtyRect = NSRect(x: 0, y: 0, width: 100, height: 120)
        NSColor.clear.setFill(); oversizedDirtyRect.fill(using: .copy)
        editor.ruler.drawHashMarksAndLabels(in: oversizedDirtyRect)
        NSGraphicsContext.restoreGraphicsState()
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 80, y: 60)).alphaComponent, 0, accuracy: 0.01, "Ruler must not paint over the text or toolbar")
        XCTAssertGreaterThan(editor.text.bounds.width, 400, "text=\(editor.text.frame), scroll=\(scroll.frame), ruler=\(editor.ruler.frame)")
        XCTAssertGreaterThan(editor.text.visibleRect.height, 100, "text=\(editor.text.frame), scroll=\(scroll.frame)")
        let saveControl = try XCTUnwrap(descendants(root).first { $0.identifier?.rawValue == "Docklark.Editor.Save" })
        XCTAssertFalse(scroll.convert(scroll.bounds, to: root).intersects(saveControl.convert(saveControl.bounds, to: root)))
        XCTAssertEqual(editor.ruler.index.starts.count, 3)
        XCTAssertTrue(editor.goToLine(2)); XCTAssertEqual(editor.text.selectedRange().location, 6)
        XCTAssertFalse(editor.goToLine(0))
        editor.showFind(replace: true)
        XCTAssertTrue(try XCTUnwrap(editor.text.enclosingScrollView).isFindBarVisible)
        editor.text.insertText("changed", replacementRange: NSRange(location: 6, length: 6))
        XCTAssertTrue(editor.hasUnsavedChanges); XCTAssertTrue(try XCTUnwrap(editor.window).isDocumentEdited)
        var reviews: [TextDifference] = []
        editor.approveSave = { diff, _ in reviews.append(diff); return false }
        editor.save(); try await f.wait { !editor.isBusy }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\nsecond\n")
        XCTAssertTrue(editor.hasUnsavedChanges); XCTAssertEqual(reviews.first?.additions, 1)
        editor.approveSave = { _, _ in true }
        editor.save(); try await f.wait { !editor.isBusy && !editor.hasUnsavedChanges }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\nchanged\n")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        editor.text.insertText("draft", replacementRange: NSRange(location: 0, length: 5))
        try Data("external edit".utf8).write(to: file)
        editor.save(); try await f.wait { !editor.isBusy }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external edit")
        XCTAssertTrue(editor.hasUnsavedChanges)
        editor.requestSaveAsName = { _ in "copy.txt" }
        editor.save(asNew: true); try await f.wait { !editor.isBusy && !editor.hasUnsavedChanges }
        XCTAssertEqual(editor.snapshot?.path.lastName?.utf8, "copy.txt")
        XCTAssertEqual(try String(contentsOf: f.directory.appendingPathComponent("copy.txt"), encoding: .utf8), editor.text.string)
        editor.text.insertText("unsaved", replacementRange: NSRange(location: 0, length: 5))
        editor.approveSave = { _, _ in f.session.close(); return true }
        editor.save(); try await f.wait { !editor.isBusy }
        XCTAssertTrue(editor.hasUnsavedChanges); XCTAssertFalse(editor.text.isEditable)
        editor.approveDiscard = { false }
        XCTAssertFalse(editor.windowShouldClose(try XCTUnwrap(editor.window)))
        var prompted = false
        XCTAssertFalse(SFTPTextEditorController.confirmApplicationTermination { detail in prompted = detail.contains("copy.txt"); return false })
        XCTAssertTrue(prompted); XCTAssertTrue(editor.hasUnsavedChanges)
    }
    func testEditorEncodingReadOnlyBinaryAndAsyncLineIndexRejectStaleResult() async throws {
        let (f, _) = try await fixture(), endpoint = try XCTUnwrap(f.session.sftpEndpoint)
        let encoded = try XCTUnwrap("中文\n第二行".data(using: SFTPTextSnapshot.gb18030))
        let snapshot = SFTPTextSnapshot(path: "/fixture", attributes: .init(), data: encoded, atomicSave: true)
        let editor = SFTPTextEditorController(endpoint: endpoint, path: snapshot.path, initialSnapshot: snapshot, isCurrent: { true })
        defer { editor.close() }
        XCTAssertFalse(editor.text.isEditable)
        editor.encoding.selectItem(at: 1); editor.changeEncoding()
        XCTAssertEqual(editor.text.string, "中文\n第二行"); XCTAssertTrue(editor.text.isEditable)
        editor.text.string = String(repeating: "line\n", count: 20000); editor.text.didChangeText()
        XCTAssertTrue(editor.ruler.isIndexing)
        editor.text.string = "short"; editor.text.didChangeText()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(editor.ruler.index.length, 5); XCTAssertEqual(editor.ruler.index.starts.count, 1)
        editor.text.string = String(repeating: "x", count: SFTPTextSnapshot.maximumBytes + 1); editor.text.didChangeText()
        var reviewed = false; editor.approveSave = { _, _ in reviewed = true; return true }
        editor.save(); XCTAssertFalse(editor.isBusy); XCTAssertFalse(reviewed)
        XCTAssertTrue(editor.status.stringValue.contains("2 MiB"))
        let binary = SFTPTextSnapshot(path: "/binary", attributes: .init(), data: Data([0, 1, 2]), atomicSave: false)
        let viewer = SFTPTextEditorController(endpoint: endpoint, path: binary.path, initialSnapshot: binary, isCurrent: { true })
        defer { viewer.close() }
        XCTAssertFalse(viewer.text.isEditable); XCTAssertFalse(viewer.hasUnsavedChanges)
    }
    func testClosingBrowserRetainsMinimizedEditorAndDisconnectKeepsUnsavedDraft() async throws {
        let (f, _) = try await fixture()
        let file = f.directory.appendingPathComponent("retained.txt"); try Data("original".utf8).write(to: file)
        var browser = try XCTUnwrap(SFTPBrowserCoordinator.shared.browser(for: f.session)) as SFTPBrowserWindowController?
        browser?.navigateToTerminalDirectory(f.directory.path); browser?.present()
        try await f.wait { browser?.verifiedDirectory != nil }
        browser?.remotePane.onEditFile?(.init(name: "retained.txt", attributes: .init(size: 8, permissions: 0o100600)))
        try await f.wait { SFTPTextEditorController.presentedEditors.contains { $0.snapshot?.path.lastName?.utf8 == "retained.txt" } }
        let editor = try XCTUnwrap(SFTPTextEditorController.presentedEditors.first { $0.snapshot?.path.lastName?.utf8 == "retained.txt" })
        defer { editor.close() }
        editor.text.insertText("changed", replacementRange: NSRange(location: 0, length: 8))
        editor.window?.miniaturize(nil)
        browser?.window?.close(); browser = nil
        XCTAssertTrue(editor.isOpen); XCTAssertTrue(editor.hasUnsavedChanges); XCTAssertTrue(editor.text.isEditable)
        XCTAssertTrue(SFTPTextEditorController.presentedEditors.contains { $0 === editor })
        f.session.close(); editor.checkValidity()
        XCTAssertFalse(editor.text.isEditable); XCTAssertEqual(editor.text.string, "changed")
        XCTAssertTrue(editor.hasUnsavedChanges)
    }
}
