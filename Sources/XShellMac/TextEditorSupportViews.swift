import AppKit
import SessionCore

@MainActor
final class RemoteTextEditorWindow: NSWindow {
    var onSave: ((Bool) -> Void)?
    var onFind: ((Bool) -> Void)?
    var onGoToLine: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let text = firstResponder as? NSTextView, text.hasMarkedText() { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if key == "s", flags == .command || flags == [.command, .shift] { onSave?(flags.contains(.shift)); return true }
        if key == "f", flags == .command || flags == [.command, .option] { onFind?(flags.contains(.option)); return true }
        if key == "l", flags == .command { onGoToLine?(); return true }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class TextLineNumberRuler: NSRulerView {
    private weak var text: NSTextView?
    private(set) var index = TextLineIndex("")
    private(set) var isIndexing = false
    var onIndexChanged: (() -> Void)?
    private var task: Task<Void, Never>?
    private var revision = UUID()
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    override var isFlipped: Bool { true }
    init(scroll: NSScrollView, text: NSTextView) {
        self.text = text
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = text; ruleThickness = 42
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        // Keep the native ruler accessibility; ignoring it hides the scroll view's text and find bar on macOS.
    }
    required init(coder: NSCoder) { fatalError("Use init(scroll:text:)") }
    isolated deinit { task?.cancel(); NotificationCenter.default.removeObserver(self) }
    @objc private func scrolled() { needsDisplay = true }
    func updateIndex() {
        task?.cancel(); let ticket = UUID(); revision = ticket
        let value = text?.string ?? ""
        if value.utf16.count < 65536 { apply(TextLineIndex(value)); return }
        isIndexing = true; needsDisplay = true
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { TextLineIndex(value) }.value
            guard let self, self.revision == ticket, !Task.isCancelled else { return }
            self.task = nil; self.apply(result)
        }
    }
    private func apply(_ value: TextLineIndex) {
        index = value; isIndexing = false
        ruleThickness = max(42, (String(index.starts.count) as NSString).size(withAttributes: [.font: font]).width + 16)
        needsDisplay = true; onIndexChanged?()
    }
    override func drawHashMarksAndLabels(in rect: NSRect) {
        // AppKit can invalidate beyond the ruler bounds. Keep its background out of the editor and toolbar.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: bounds).addClip()
        NSColor.controlBackgroundColor.setFill(); bounds.intersection(rect).fill()
        NSColor.separatorColor.setFill(); NSRect(x: ruleThickness - 1, y: bounds.minY, width: 1, height: bounds.height).fill()
        guard !isIndexing, let text, let layout = text.layoutManager, let container = text.textContainer else { return }
        let visible = text.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
        layout.enumerateLineFragments(forGlyphRange: glyphs) { [weak self] lineRect, _, _, glyphRange, _ in
            guard let self else { return }
            let location = layout.characterIndexForGlyph(at: glyphRange.location)
            let line = self.index.line(at: location)
            guard self.index.starts[line - 1] == location else { return }
            self.drawNumber(line, at: lineRect.minY + text.textContainerOrigin.y, text: text, attributes: attributes)
        }
        if index.starts.last == index.length {
            drawNumber(index.starts.count, at: layout.extraLineFragmentRect.minY + text.textContainerOrigin.y, text: text, attributes: attributes)
        }
    }
    private func drawNumber(_ number: Int, at y: CGFloat, text: NSTextView, attributes: [NSAttributedString.Key: Any]) {
        let point = convert(NSPoint(x: 0, y: y), from: text), value = String(number) as NSString
        value.draw(at: NSPoint(x: ruleThickness - value.size(withAttributes: attributes).width - 8, y: point.y + 1), withAttributes: attributes)
    }
}

@MainActor
func confirmTextSave(_ difference: TextDifference, path: String) -> Bool {
    let alert = NSAlert(); alert.messageText = toolText("保存前检查差异", "Review changes before saving")
    alert.informativeText = path + "\n" + toolText("新增 \(difference.additions) 行，删除 \(difference.removals) 行", "\(difference.additions) added, \(difference.removals) removed")
        + (difference.isCoarse ? toolText(" · 大段变化按替换区间显示", " · Large changes shown as a replacement region") : "")
        + (difference.isTruncated ? toolText("\n预览已截断；保存使用完整编辑内容。", "\nPreview truncated; saving uses the entire edited text.") : "")
    let text = NSTextView(); text.isEditable = false; text.isRichText = true; text.isSelectable = true
    text.isVerticallyResizable = true; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
    text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    let output = NSMutableAttributedString()
    for line in difference.lines {
        let prefix = line.kind == .added ? "+ " : line.kind == .removed ? "− " : "  "
        let background = line.kind == .added ? NSColor.systemGreen.withAlphaComponent(0.12) : line.kind == .removed ? NSColor.systemRed.withAlphaComponent(0.12) : NSColor.clear
        output.append(NSAttributedString(string: prefix + line.text.replacingOccurrences(of: "\r", with: "␍") + "\n", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor, .backgroundColor: background]))
    }
    text.textStorage?.setAttributedString(output)
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 740, height: 390)); scroll.hasVerticalScroller = true; scroll.documentView = text
    alert.accessoryView = scroll; alert.addButton(withTitle: toolText("保存到远端", "Save remote")); alert.addButton(withTitle: toolText("返回编辑", "Back to editing"))
    return alert.runModal() == .alertFirstButtonReturn
}
