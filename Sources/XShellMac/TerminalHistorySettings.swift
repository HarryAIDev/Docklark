import AppKit
import SessionCore

@MainActor
final class TerminalHistorySettings {
    static let shared = TerminalHistorySettings()
    static let defaultLines = 10_000
    static let range = 1...100_000
    static let changed = Notification.Name("Docklark.TerminalHistoryChanged")
    private static let key = "Docklark.TerminalScrollbackLines"
    private let defaults: UserDefaults
    private let terminals = NSHashTable<DocklarkTerminalView>.weakObjects()
    private var controller: TerminalHistoryController?
    private(set) var lines: Int

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let value = defaults.object(forKey: Self.key) as? Int
        lines = value.flatMap { Self.range.contains($0) ? $0 : nil } ?? Self.defaultLines
    }
    func register(_ terminal: DocklarkTerminalView) { terminals.add(terminal); terminal.applyHistoryLimit(lines) }
    func unregister(_ terminal: DocklarkTerminalView) { terminals.remove(terminal) }
    @discardableResult
    func set(lines: Int) -> Bool {
        guard Self.range.contains(lines) else { return false }
        self.lines = lines; defaults.set(lines, forKey: Self.key)
        for terminal in terminals.allObjects { terminal.applyHistoryLimit(lines) }
        NotificationCenter.default.post(name: Self.changed, object: self)
        return true
    }
    func restoreDefaults() { set(lines: Self.defaultLines) }
    func showSettings() {
        if controller == nil { controller = TerminalHistoryController(settings: self) }
        controller?.refresh(); controller?.showWindow(nil); controller?.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class TerminalHistoryController: NSWindowController, NSTextFieldDelegate {
    private unowned let settings: TerminalHistorySettings
    let input = NSTextField(string: "")
    let errorLabel = label("", small: true)
    let saveButton = NSButton(title: L10n.text("common.save"), target: nil, action: nil)
    init(settings: TerminalHistorySettings) {
        self.settings = settings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 220), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.text("terminal_history.title"); window.isReleasedWhenClosed = false
        input.delegate = self; input.setAccessibilityLabel(L10n.text("terminal_history.lines"))
        input.widthAnchor.constraint(equalToConstant: 130).isActive = true
        let row = NSStackView(views: [label(L10n.text("terminal_history.lines")), input]); row.spacing = 12
        let note = NSTextField(wrappingLabelWithString: L10n.text("terminal_history.note")); note.font = .systemFont(ofSize: 12)
        note.preferredMaxLayoutWidth = 400
        errorLabel.textColor = .systemRed
        saveButton.target = self; saveButton.action = #selector(save); saveButton.keyEquivalent = "\r"
        let restore = ActionButton(L10n.text("common.restore_defaults")) { [weak settings] in settings?.restoreDefaults() }
        let buttons = NSStackView(views: [saveButton, restore]); buttons.spacing = 12
        let stack = NSStackView(views: [row, note, errorLabel, buttons]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        if let root = window.contentView { pin(stack, to: root, inset: 20) }
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: TerminalHistorySettings.changed, object: settings)
        refresh(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(settings:)") }
    private var enteredLines: Int? {
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let value = Int(text), TerminalHistorySettings.range.contains(value) else { return nil }
        return value
    }
    @objc func refresh() { input.stringValue = String(settings.lines); validateInput() }
    func controlTextDidChange(_ obj: Notification) { validateInput() }
    private func validateInput() {
        saveButton.isEnabled = enteredLines != nil
        errorLabel.stringValue = enteredLines == nil ? L10n.text("terminal_history.invalid") : ""
    }
    @objc func save() { if let value = enteredLines { settings.set(lines: value) } }
}
