import AppKit
import SessionCore

@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void
    private let actionFile: String
    private let actionLine: UInt
    init(_ title: String, file: String = #fileID, line: UInt = #line, action: @escaping () -> Void) {
        actionFile = file; actionLine = line
        handler = action; super.init(title: title, action: nil, keyEquivalent: "")
        target = self; self.action = #selector(invoke)
    }
    required init(coder: NSCoder) { fatalError("Use init") }
    @objc private func invoke() {
        let trace = RuntimeTrace("ui", "dynamic_menu_action", file: actionFile, line: actionLine)
        handler(); trace.finish("returned")
    }
}

@MainActor
final class ActionButton: WorkspaceHoverButton {
    var handler: (() -> Void)?
    private let actionFile: String
    private let actionLine: UInt
    init(_ title: String, file: String = #fileID, line: UInt = #line, action: @escaping () -> Void) {
        actionFile = file; actionLine = line
        handler = action
        super.init(frame: .zero)
        hoverFeedback.enabled = false
        self.title = title; bezelStyle = .rounded; target = self; self.action = #selector(invoke)
        font = .systemFont(ofSize: 12)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    @objc private func invoke() {
        let trace = RuntimeTrace("ui", "button_action", file: actionFile, line: actionLine)
        handler?(); trace.finish(handler == nil ? "no_handler" : "returned")
    }
}
@MainActor
func message(_ title: String, _ detail: String = "", scrollable: Bool = false, file: String = #fileID, line: UInt = #line) {
    // Dialog titles/details can include server output or credentials. Log the call site only.
    let trace = RuntimeTrace("ui", "message_dialog", file: file, line: line)
    defer { trace.finish("dismissed") }
    let alert = informationAlert(title, detail, scrollable: scrollable)
    alert.addButton(withTitle: L10n.text("common.ok")); alert.runModal()
}
@MainActor
func informationAlert(_ title: String, _ detail: String, scrollable: Bool = false) -> NSAlert {
    let alert = NSAlert(); alert.messageText = title
    if scrollable || detail.count > 1800 {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        text.isEditable = false; text.isRichText = false; text.isSelectable = true
        text.font = .systemFont(ofSize: 12); text.string = detail
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = .width; text.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView(frame: text.frame); scroll.hasVerticalScroller = true; scroll.documentView = text
        alert.accessoryView = scroll
    } else { alert.informativeText = detail }
    return alert
}
@MainActor
func confirm(_ title: String, _ detail: String, accept: String = L10n.text("common.continue"), file: String = #fileID, line: UInt = #line) -> Bool {
    let trace = RuntimeTrace("ui", "confirmation_dialog", file: file, line: line)
    let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
    alert.addButton(withTitle: accept); alert.addButton(withTitle: L10n.text("common.cancel"))
    let accepted = alert.runModal() == .alertFirstButtonReturn
    trace.finish(accepted ? "accepted" : "cancelled")
    return accepted
}
@MainActor
func label(_ text: String, small: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: small ? 11 : 12)
    field.lineBreakMode = .byTruncatingMiddle
    return field
}
@MainActor
func pin(_ child: NSView, to parent: NSView, inset: CGFloat = 0) {
    child.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(child)
    NSLayoutConstraint.activate([
        child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
        child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
        child.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
        child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)
    ])
}
@MainActor
final class HorizontalBar: NSScrollView {
    let row: NSStackView
    var contextMenuProvider: (() -> NSMenu)?
    var scrollsVerticallyToHorizontally = false
    private let overlayScrolling: Bool
    // AppKit reapplies device-specific styles after attachment or input changes.
    // Compact tabs opt out so a legacy scroller cannot take their content height.
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = overlayScrolling ? .overlay : newValue }
    }
    init(height: CGFloat = 32, overlayScrolling: Bool = false, row: NSStackView = NSStackView()) {
        self.overlayScrolling = overlayScrolling; self.row = row
        super.init(frame: .zero)
        if overlayScrolling { scrollerStyle = .overlay }
        drawsBackground = false; hasHorizontalScroller = true; hasVerticalScroller = false
        autohidesScrollers = true; borderType = .noBorder
        row.orientation = .horizontal; row.spacing = 4; row.alignment = .centerY
        // The default gravity-area distribution spreads tab groups across the whole
        // viewport. Keep items adjacent and let only the final spacer consume slack.
        row.distribution = .fill
        row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        documentView = row
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        row.heightAnchor.constraint(equalTo: contentView.heightAnchor).isActive = true
        row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor).isActive = true
        row.widthAnchor.constraint(greaterThanOrEqualTo: contentView.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenuProvider?() ?? super.menu(for: event) }
    override func scrollWheel(with event: NSEvent) {
        guard scrollsVerticallyToHorizontally, abs(event.scrollingDeltaX) < abs(event.scrollingDeltaY) else {
            super.scrollWheel(with: event); return
        }
        scrollHorizontally(by: -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 12))
    }
    func scrollHorizontally(by delta: CGFloat) {
        guard delta.isFinite else { return }
        let limit = max(0, row.bounds.width - contentView.bounds.width)
        let x = min(limit, max(0, contentView.bounds.minX + delta))
        contentView.scroll(to: NSPoint(x: x, y: 0)); reflectScrolledClipView(contentView)
    }
    func replace(_ views: [NSView]) {
        for view in row.arrangedSubviews { row.removeArrangedSubview(view); view.removeFromSuperview() }
        for view in views {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(view)
        }
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
        let preferEmpty = spacer.widthAnchor.constraint(equalToConstant: 0)
        preferEmpty.priority = NSLayoutConstraint.Priority(1)
        preferEmpty.isActive = true
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        row.addArrangedSubview(spacer)
        needsLayout = true
    }
    override func layout() { super.layout(); if scrollsVerticallyToHorizontally { scrollHorizontally(by: 0) } }
}
@MainActor
final class FileDropView: NSView {
    var onFiles: (([URL]) -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([.fileURL]) }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func urls(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { urls(sender).isEmpty ? [] : .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let selected = urls(sender)
        RuntimeLog.shared.debug("ui", "terminal_file_drop", fields: ["file_count": String(selected.count), "has_handler": String(onFiles != nil)])
        guard !selected.isEmpty, let onFiles else { return false }
        onFiles(selected); return true
    }
}
