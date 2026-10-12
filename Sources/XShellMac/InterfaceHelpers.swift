import AppKit

@MainActor
final class ActionButton: NSButton {
    var handler: (() -> Void)?
    init(_ title: String, action: @escaping () -> Void) {
        handler = action
        super.init(frame: .zero)
        self.title = title; bezelStyle = .rounded; target = self; self.action = #selector(invoke)
        font = .systemFont(ofSize: 12)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    @objc private func invoke() { handler?() }
}
@MainActor
func message(_ title: String, _ detail: String = "") {
    let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
    alert.addButton(withTitle: "确定"); alert.runModal()
}
@MainActor
func confirm(_ title: String, _ detail: String, accept: String = "继续") -> Bool {
    let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
    alert.addButton(withTitle: accept); alert.addButton(withTitle: "取消")
    return alert.runModal() == .alertFirstButtonReturn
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
    let row = NSStackView()
    init(height: CGFloat = 32) {
        super.init(frame: .zero)
        drawsBackground = false; hasHorizontalScroller = true; hasVerticalScroller = false
        autohidesScrollers = true; borderType = .noBorder
        row.orientation = .horizontal; row.spacing = 4; row.alignment = .centerY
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
    func replace(_ views: [NSView]) {
        for view in row.arrangedSubviews { row.removeArrangedSubview(view); view.removeFromSuperview() }
        views.forEach { row.addArrangedSubview($0) }
    }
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
        guard !selected.isEmpty, let onFiles else { return false }
        onFiles(selected); return true
    }
}
