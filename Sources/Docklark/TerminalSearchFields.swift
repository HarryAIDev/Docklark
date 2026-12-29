import AppKit
import SessionCore
import SwiftTerm

@MainActor
final class TerminalSearchField: NSSearchField {
    var onFocus: (() -> Void)?
    override func becomeFirstResponder() -> Bool {
        let focused = super.becomeFirstResponder()
        if focused { onFocus?() }
        return focused
    }
}

@MainActor
final class TerminalSearchEntry {
    typealias Result = (session: SSHSession, snapshot: TerminalSearchSnapshot)
    let slot: Int
    let field = TerminalSearchField()
    let swatch = NSColorWell()
    let count = NSTextField(labelWithString: "")
    let remove = ActionButton("") {}
    var snapshots: [Result] = []
    var cursor: (id: UUID, index: Int)?
    var signature = ""
    var matchCount: Int { snapshots.reduce(0) { $0 + $1.snapshot.matches.count } }
    private(set) var detail = ""
    private(set) var hasError = false

    init(slot: Int) {
        self.slot = slot
        field.placeholderString = L10n.text("terminal_search_controller.find_text")
        field.identifier = .init(slot == 0 ? "Docklark.Search.Query" : "Docklark.Search.Query.\(slot)")
        field.setAccessibilityLabel(L10n.text("terminal_search_controller.find_text") + " \(slot + 1)")
        // Typing updates decorations. Only explicit submission navigates.
        field.sendsWholeSearchString = true
        field.sendsSearchStringImmediately = false
        swatch.colorWellStyle = .minimal
        let swatchLabel = L10n.text("terminal_search_controller.all_matches")
        swatch.toolTip = swatchLabel
        swatch.setAccessibilityLabel(swatchLabel + " \(slot + 1)")
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.alignment = .right
        count.lineBreakMode = .byTruncatingTail
        TerminalSearchFields.configure(remove, symbol: "minus.circle", key: "remove_keyword", id: "Remove.\(slot)")
    }

    func reset() {
        snapshots.removeAll(); cursor = nil; signature = ""
        setStatus(L10n.text("terminal_search_controller.enter_text_to_find"), compact: "")
    }

    func setStatus(_ message: String, compact: String, error: Bool = false) {
        detail = message; hasError = error
        count.stringValue = compact; count.toolTip = message
        count.textColor = error ? .systemRed : .secondaryLabelColor
        count.setAccessibilityLabel(message); field.toolTip = message
    }
}

/// Moves intact between the inline overlay and the detached window, retaining field
/// identity, colors and per-keyword navigation when a different row is selected.
@MainActor
final class TerminalSearchFields: NSView {
    static let rowStep: CGFloat = 30
    let add = ActionButton("") {}
    private(set) var entries: [TerminalSearchEntry] = []
    var extraHeight: CGFloat { CGFloat(max(0, entries.count - 1)) * Self.rowStep }

    override init(frame: NSRect) {
        super.init(frame: frame)
        Self.configure(add, symbol: "plus", key: "add_keyword", id: "Add")
        addSubview(add)
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    fileprivate static func configure(_ button: NSButton, symbol: String, key: String, id: String) {
        let title = L10n.text("terminal_search_controller." + key)
        button.isBordered = false; button.bezelStyle = .smallSquare; button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.toolTip = title; button.setAccessibilityLabel(title)
        button.identifier = .init("Docklark.Search." + id)
    }
    func append(_ entry: TerminalSearchEntry) {
        entries.append(entry)
        for view in [entry.field, entry.swatch, entry.count, entry.remove] { addSubview(view) }
        add.isEnabled = entries.count < SearchColorSettings.slotCount
        needsLayout = true
    }
    func remove(_ entry: TerminalSearchEntry) {
        entry.swatch.deactivate()
        for view in [entry.field, entry.swatch, entry.count, entry.remove] { view.removeFromSuperview() }
        entries.removeAll { $0 === entry }
        add.isEnabled = true; needsLayout = true
    }
    override func layout() {
        super.layout()
        guard !entries.isEmpty else { return }
        let multi = entries.count > 1
        let step = min(Self.rowStep, (bounds.height + 6) / CGFloat(entries.count))
        let height = min(24, step)
        let top = (bounds.height + CGFloat(entries.count - 1) * step - height) / 2
        let width = bounds.width
        add.frame = NSRect(x: max(0, width - 22), y: top, width: 22, height: height)
        for (index, entry) in entries.enumerated() {
            let y = top - CGFloat(index) * step
            let showColor = multi && width >= 144
            let showCount = multi && width >= 235
            entry.remove.isHidden = !multi; entry.swatch.isHidden = !showColor; entry.count.isHidden = !showCount
            let left: CGFloat = showColor ? 26 : 0
            var right = width - 26
            if multi { right -= 22 }
            entry.remove.frame = NSRect(x: right, y: y, width: 22, height: height)
            if showCount {
                let w: CGFloat = width >= 310 ? 88 : 60
                right -= w + 4
                entry.count.frame = NSRect(x: right, y: y + (height - 16) / 2, width: w, height: 16)
            }
            entry.swatch.frame = NSRect(x: 1, y: y + (height - 18) / 2, width: 20, height: 18)
            entry.field.frame = NSRect(x: left, y: y, width: max(0, right - left - 2), height: height)
        }
    }
}
