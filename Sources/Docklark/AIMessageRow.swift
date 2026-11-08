import AppKit
import SessionCore

@MainActor
final class AIMessageRow: NSView {
    private let root = NSStackView()
    private var message: AIMessage?
    private var toolCard: AIToolCallView?
    private var content: AIMessageContentView?
    private let stage: (String, AIMessage) -> Void
    private let save: (String) -> Void
    private let execute: (String, AIMessage) -> Void
    init(message: AIMessage, stage: @escaping (String, AIMessage) -> Void, save: @escaping (String) -> Void, execute: @escaping (String, AIMessage) -> Void) {
        self.stage = stage; self.save = save; self.execute = execute
        super.init(frame: .zero)
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 9
        root.distribution = .fill
        pin(root, to: self); update(message)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func add(_ view: NSView) { root.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
    static func surface(_ body: NSView, accent: Bool = false) -> NSBox {
        let box = NSBox(); box.boxType = .custom; box.titlePosition = .noTitle
        box.borderWidth = 1; box.cornerRadius = 9; box.borderColor = .separatorColor
        box.fillColor = accent ? NSColor.controlAccentColor.withAlphaComponent(0.10) : NSColor.controlBackgroundColor
        box.contentViewMargins = .zero
        pin(body, to: box.contentView!, inset: 10)
        return box
    }
    static func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
    static func export(_ value: String, name: String, window: NSWindow?) {
        guard let window else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = name
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do { try Data(value.utf8).write(to: url, options: .atomic) }
            catch { let alert = NSAlert(error: error); alert.beginSheetModal(for: window) }
        }
    }
    func update(_ message: AIMessage) {
        guard self.message != message else { return }; self.message = message; render()
    }
    private func render() {
        guard let message else { return }
        if let record = message.toolRecord {
            content = nil
            if toolCard == nil {
                root.arrangedSubviews.forEach { root.removeArrangedSubview($0); $0.removeFromSuperview() }
                let card = AIToolCallView(); toolCard = card; add(card)
            }
            toolCard?.update(record, message: message); return
        }
        toolCard = nil
        if content == nil {
            root.arrangedSubviews.forEach { root.removeArrangedSubview($0); $0.removeFromSuperview() }
            let next = AIMessageContentView(stage: stage, save: save, execute: execute)
            content = next; add(next)
        }
        content?.update(message)
    }

}

@MainActor
enum AIMarkdownRenderer {
    static func render(_ text: String) -> NSAttributedString {
        let output = NSMutableAttributedString(); var fence: String?
        for line in text.components(separatedBy: "\n") {
            if let rendered = renderLine(line, fence: &fence) { output.append(rendered) }
        }
        return output
    }
    static func renderLine(_ line: String, fence: inout String?) -> NSAttributedString? {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let current = fence {
                if trimmed.hasPrefix(current), trimmed.allSatisfy({ $0 == current.first! }) { fence = nil; return nil }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(while: { $0 == trimmed.first! })); return nil
            }
            let heading = fence == nil ? line.prefix(while: { $0 == "#" }).count : 0
            let source = heading > 0 && heading <= 6 && line.dropFirst(heading).first == " " ? String(line.dropFirst(heading + 1)) : line
            var attributed = fence != nil ? AttributedString(source) : (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
            let runs = attributed.runs.map { ($0.range, $0.inlinePresentationIntent) }
            for (range, _) in runs {
                attributed[range].link = nil
            }
            let rendered = NSMutableAttributedString(attributedString: NSAttributedString(attributed))
            for (range, intent) in runs {
                let location = String(attributed.characters[..<range.lowerBound]).utf16.count
                let length = String(attributed.characters[range]).utf16.count
                let mono = fence != nil || intent?.contains(.code) == true
                let bold = heading > 0 || intent?.contains(.stronglyEmphasized) == true
                rendered.addAttributes([.font: mono ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) : NSFont.systemFont(ofSize: heading > 0 ? 15 : 13, weight: bold ? .semibold : .regular), .foregroundColor: NSColor.labelColor], range: NSRange(location: location, length: length))
            }
            let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 3; paragraph.paragraphSpacing = 3
            rendered.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: rendered.length))
            rendered.append(NSAttributedString(string: "\n")); return rendered
    }
}
