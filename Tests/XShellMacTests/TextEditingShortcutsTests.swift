import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class TextEditingShortcutsTests: XCTestCase {
    private func key(_ letter: String, window: NSWindow, flags: NSEvent.ModifierFlags = .control,
                     type: NSEvent.EventType = .keyDown) -> NSEvent {
        let codes: [String: UInt16] = ["a": 0, "c": 8, "v": 9, "x": 7, "z": 6, "y": 16]
        return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 1,
            windowNumber: window.windowNumber, context: nil, characters: letter, charactersIgnoringModifiers: letter,
            isARepeat: false, keyCode: codes[letter] ?? 0)!
    }
    private func route(_ letter: String, in window: NSWindow, flags: NSEvent.ModifierFlags = .control) -> Bool {
        TextEditingShortcuts.route(key(letter, window: window, flags: flags), window: window, isKeyWindow: true, modalWindow: nil)
    }
    private func window(_ view: NSView) -> NSWindow {
        _ = NSApplication.shared
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 16, y: 80, width: 560, height: view is NSTextField ? 28 : 140)
        window.contentView?.addSubview(view); window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        addTeardownBlock { @MainActor in window.close() }
        return window
    }
    private func preserveClipboard() {
        let items = NSPasteboard.general.pasteboardItems?.map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        } ?? []
        addTeardownBlock { @MainActor in
            NSPasteboard.general.clearContents()
            let restored = items.map { values in
                let item = NSPasteboardItem(); for (type, data) in values { item.setData(data, forType: type) }; return item
            }
            NSPasteboard.general.writeObjects(restored)
        }
    }
    private func clipboard(_ text: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }

    func testNativeTextSearchComboAndConnectionFieldsUseControlEditing() throws {
        preserveClipboard()
        let connection = makeConnectionEditor()
        defer { connection.window?.close() }
        for field in [NSTextField(), NSSearchField(), NSComboBox()] {
            field.stringValue = "中文 alpha 🙂"
            let window = window(field), editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.setSelectedRange(NSRange(location: 2, length: 0))
            XCTAssertTrue(route("a", in: window)); XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertTrue(route("c", in: window)); XCTAssertEqual(NSPasteboard.general.string(forType: .string), "中文 alpha 🙂")
            XCTAssertTrue(route("x", in: window)); XCTAssertEqual(editor.string, "")
            XCTAssertTrue(route("v", in: window)); XCTAssertEqual(editor.string, "中文 alpha 🙂")
            window.close()
        }
        let window = try XCTUnwrap(connection.window)
        window.makeKeyAndOrderFront(nil); connection.nameField.stringValue = "连接属性测试"
        XCTAssertTrue(window.makeFirstResponder(connection.nameField))
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        fieldEditor.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertTrue(route("a", in: window))
        XCTAssertEqual(fieldEditor.selectedRange().length, "连接属性测试".utf16.count)
    }

    func testMultilineAndComposerUndoRedoUseNativeUndoManagers() throws {
        preserveClipboard()
        for editor in [NSTextView(), CommandComposerView()] {
            editor.isRichText = false; editor.allowsUndo = true
            let window = window(editor)
            var submissions = 0; (editor as? CommandComposerView)?.onSubmit = { submissions += 1 }
            clipboard("first\nsecond")
            XCTAssertTrue(route("v", in: window)); editor.breakUndoCoalescing()
            XCTAssertEqual(editor.string, "first\nsecond"); XCTAssertEqual(submissions, 0)
            XCTAssertTrue(route("a", in: window)); XCTAssertEqual(editor.selectedRange().length, editor.string.utf16.count)
            XCTAssertTrue(route("c", in: window)); XCTAssertEqual(NSPasteboard.general.string(forType: .string), editor.string)
            XCTAssertTrue(route("z", in: window)); XCTAssertEqual(editor.string, "")
            XCTAssertTrue(route("y", in: window)); XCTAssertEqual(editor.string, "first\nsecond")
            XCTAssertTrue(route("z", in: window)); XCTAssertTrue(route("z", in: window, flags: [.control, .shift]))
            XCTAssertEqual(editor.string, "first\nsecond")
            window.close()
        }
    }

    func testSecureFieldSupportsSelectAndPasteButDoesNotExportSecrets() throws {
        preserveClipboard()
        let field = NSSecureTextField(string: "test secret"), window = window(field)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        clipboard("clipboard sentinel")
        XCTAssertTrue(route("a", in: window)); XCTAssertEqual(editor.selectedRange().length, "test secret".utf16.count)
        XCTAssertTrue(route("c", in: window)); XCTAssertEqual(NSPasteboard.general.string(forType: .string), "clipboard sentinel")
        XCTAssertTrue(route("x", in: window)); XCTAssertEqual(NSPasteboard.general.string(forType: .string), "clipboard sentinel")
        clipboard("replacement")
        XCTAssertTrue(route("v", in: window)); XCTAssertEqual(editor.string, "replacement")
    }

    func testSingleLineFieldUndoRedoRestoresEditedText() throws {
        preserveClipboard()
        let field = NSTextField(string: "original"), window = window(field)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        clipboard("updated")
        XCTAssertTrue(route("a", in: window)); XCTAssertTrue(route("v", in: window))
        XCTAssertEqual(editor.string, "updated")
        XCTAssertTrue(route("z", in: window)); XCTAssertEqual(editor.string, "original")
        XCTAssertTrue(route("y", in: window)); XCTAssertEqual(editor.string, "updated")
    }

    func testConnectionNotesAndQuickCommandEditingCanUndoPaste() throws {
        preserveClipboard()
        let connection = makeConnectionEditor()
        connection.categoryTabs.selectTabViewItem(at: 1)
        let connectionWindow = try XCTUnwrap(connection.window)
        connectionWindow.makeKeyAndOrderFront(nil)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let notes = try XCTUnwrap(descendants(try XCTUnwrap(connection.categoryTabs.selectedTabViewItem?.view))
            .compactMap { $0 as? NSTextView }.first { $0.isEditable && !$0.isFieldEditor })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-text-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let command = QuickCommandEditorController(store: store)
        command.alert.layout()
        defer { command.alert.window.orderOut(nil); connectionWindow.close() }
        for (editor, window) in [(notes, connectionWindow), (command.commandText, command.alert.window)] {
            window.makeKeyAndOrderFront(nil); window.makeFirstResponder(editor)
            clipboard("line one\nline two")
            XCTAssertTrue(route("v", in: window)); XCTAssertEqual(editor.string, "line one\nline two")
            XCTAssertTrue(route("z", in: window)); XCTAssertTrue(editor.string.isEmpty)
            XCTAssertTrue(route("y", in: window)); XCTAssertEqual(editor.string, "line one\nline two")
        }
        XCTAssertNil(connection.result); XCTAssertTrue(store.value.commands.isEmpty)
    }

    func testModalDialogUsesItsOwnEditorAndRejectsOtherWindows() throws {
        _ = NSApplication.shared
        let field = NSTextField(string: "新目录"), alert = NSAlert()
        field.frame.size = NSSize(width: 420, height: 28); alert.accessoryView = field; alert.layout()
        let window = alert.window; window.makeKeyAndOrderFront(nil); window.makeFirstResponder(field)
        defer { window.orderOut(nil) }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        XCTAssertTrue(TextEditingShortcuts.route(key("a", window: window), window: window, isKeyWindow: true, modalWindow: window))
        XCTAssertEqual(editor.selectedRange().length, 3)
        let other = self.window(NSTextView())
        XCTAssertFalse(TextEditingShortcuts.route(key("a", window: other), window: other, isKeyWindow: true, modalWindow: window))
        XCTAssertFalse(TextEditingShortcuts.route(key("a", window: other), window: window, isKeyWindow: true, modalWindow: nil))
    }

    func testIMEReadOnlyDisabledAndModifiedShortcutsKeepNativeBehavior() throws {
        let editor = NSTextView(), window = window(editor)
        editor.string = "content"; editor.setSelectedRange(NSRange(location: 2, length: 0))
        for flags: NSEvent.ModifierFlags in [.command, [.control, .option], [.control, .shift], [.control, .command], []] {
            XCTAssertFalse(route("a", in: window, flags: flags))
        }
        XCTAssertFalse(TextEditingShortcuts.route(key("a", window: window), window: window, isKeyWindow: false, modalWindow: nil))
        XCTAssertFalse(TextEditingShortcuts.route(key("a", window: window, type: .keyUp), window: window, isKeyWindow: true, modalWindow: nil))
        editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(route("a", in: window)); XCTAssertFalse(route("c", in: window)); XCTAssertTrue(editor.hasMarkedText())
        editor.unmarkText(); editor.isEditable = false
        XCTAssertTrue(route("a", in: window)); XCTAssertFalse(route("v", in: window)); XCTAssertFalse(route("x", in: window))
        editor.isSelectable = false; XCTAssertFalse(route("a", in: window))
        let field = NSTextField(string: "disabled"), fieldWindow = self.window(field)
        field.isEnabled = false; XCTAssertFalse(route("a", in: fieldWindow))
    }

    func testSheetEditorBelongsToItsModalParentAndParentDoesNotReceiveKeys() throws {
        let parentEditor = NSTextView(), parent = window(parentEditor)
        let editor = NSTextView(), sheet = window(editor)
        editor.string = "sheet draft"
        sheet.orderOut(nil); parent.beginSheet(sheet)
        defer { parent.endSheet(sheet) }
        XCTAssertTrue(sheet.makeFirstResponder(editor))
        XCTAssertTrue(TextEditingShortcuts.route(key("a", window: sheet), window: sheet, isKeyWindow: true, modalWindow: parent))
        XCTAssertEqual(editor.selectedRange().length, editor.string.utf16.count)
        XCTAssertFalse(TextEditingShortcuts.route(key("a", window: parent), window: parent, isKeyWindow: true, modalWindow: parent))
    }

    func testControlCharacterEventsAndEmptyComposerTerminalExclusion() throws {
        let composer = CommandComposerView(), window = window(composer)
        XCTAssertFalse(route("c", in: window))
        composer.string = "draft"
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 1,
            windowNumber: window.windowNumber, context: nil, characters: "\u{01}", charactersIgnoringModifiers: "\u{01}", isARepeat: false, keyCode: 0)!
        XCTAssertTrue(TextEditingShortcuts.route(event, window: window, isKeyWindow: true, modalWindow: nil))
        XCTAssertEqual(composer.selectedRange().length, 5)
        let terminal = DocklarkTerminalView(frame: .zero), terminalWindow = self.window(terminal)
        for letter in ["a", "c", "v", "x", "z", "y"] { XCTAssertFalse(route(letter, in: terminalWindow)) }
    }

    func testControlPasteKeepsSpecializedSFTPBytePathBehavior() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let path = try SFTPRemotePath(rawBytes: Data([47, 116, 109, 112, 47, 255]))
        SFTPPathPasteboard.write([path], to: pasteboard, remote: true)
        let field = SFTPPathField(), editor = SFTPPathFieldEditor()
        var pasted: SFTPRemotePath?
        field.onPastePath = { pasted = $0 }; editor.pathField = field; editor.pathPasteboard = pasteboard
        let window = window(editor)
        XCTAssertTrue(route("v", in: window)); XCTAssertEqual(pasted, path)
    }
}
