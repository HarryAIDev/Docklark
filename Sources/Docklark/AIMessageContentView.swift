import AppKit
import SessionCore

/// Completed lines are immutable while a response grows. Only the unfinished
/// tail is parsed again; a corrected/replaced response resets the cache.
@MainActor
final class AIStreamingMarkdownRenderer {
    private var previous = ""
    private var stableSourceLength = 0
    private var stableOutputLength = 0
    private var stableFence: String?
    private let output = NSMutableAttributedString()
    private(set) var renderedLineCount = 0
    func render(_ text: String) -> NSAttributedString {
        if !text.hasPrefix(previous) {
            stableSourceLength = 0; stableOutputLength = 0; stableFence = nil
            output.setAttributedString(NSAttributedString(string: ""))
        }
        if text == previous, output.length > 0 { return output.copy() as! NSAttributedString }
        previous = text
        output.deleteCharacters(in: NSRange(location: stableOutputLength, length: output.length - stableOutputLength))
        let start = String.Index(utf16Offset: stableSourceLength, in: text)
        let tail = String(text[start...]), lines = tail.components(separatedBy: "\n")
        var fence = stableFence
        for (index, line) in lines.enumerated() {
            renderedLineCount += 1
            if let rendered = AIMarkdownRenderer.renderLine(line, fence: &fence) { output.append(rendered) }
            if index < lines.count - 1 {
                stableSourceLength += line.utf16.count + 1
                stableOutputLength = output.length; stableFence = fence
            }
        }
        return output.copy() as! NSAttributedString
    }
}

@MainActor
final class AIMessageContentView: NSView {
    private enum Part: Equatable {
        case text(String), table(AIMarkdownTable), code(AICodeBlock)
        var kind: Int { switch self { case .text: 0; case .table: 1; case .code: 2 } }
    }
    private struct Block {
        let kind: Int
        let view: NSView
        let renderer: AIStreamingMarkdownRenderer?
        var part: Part?
    }
    private let root = NSStackView(), body = NSStackView()
    private let caption = NSTextField(labelWithString: ""), context = NSTextField(labelWithString: "")
    private let userText = NSTextField(wrappingLabelWithString: "")
    private var userSurface: NSBox?
    private let userFiles = AIAttachmentTray()
    private var footer: NSStackView!
    private var blocks: [Block] = []
    private var message: AIMessage?
    private let stage: (String, AIMessage) -> Void
    private let save: (String) -> Void
    private let execute: (String, AIMessage) -> Void
    init(stage: @escaping (String, AIMessage) -> Void, save: @escaping (String) -> Void, execute: @escaping (String, AIMessage) -> Void) {
        self.stage = stage; self.save = save; self.execute = execute
        super.init(frame: .zero)
        caption.font = .systemFont(ofSize: 10, weight: .medium); caption.textColor = .secondaryLabelColor
        caption.identifier = .init("Docklark.AI.Message.Caption")
        context.font = .systemFont(ofSize: 10); context.textColor = .secondaryLabelColor
        userText.isSelectable = true; userText.font = .systemFont(ofSize: 13)
        let copy = ActionButton("复制回答") { [weak self] in if let text = self?.message?.text { AIMessageRow.copy(text) } }
        let export = ActionButton("导出回答…") { [weak self] in guard let self, let message else { return }; AIMessageRow.export(message.text, name: "Docklark-AI.md", window: window) }
        for button in [copy, export] { button.controlSize = .small; button.isBordered = false; button.contentTintColor = .secondaryLabelColor }
        footer = NSStackView(views: [copy, export, NSView()]); footer.spacing = 10
        for stack in [root, body] { stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 9; stack.distribution = .fill; stack.detachesHiddenViews = true }
        for view in [caption, body, context, footer!] { root.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func update(_ message: AIMessage) {
        self.message = message
        let name = message.role == .user ? toolText("你", "You") : (message.providerName ?? "AI") + (message.model.map { " · " + $0 } ?? "")
        let suffix: String
        if let delivery = message.delivery {
            switch delivery {
            case .queued: suffix = toolText("补充 · 等待处理", "Update · queued")
            case .sending: suffix = toolText("补充 · 正在发送", "Update · sending")
            case .sent: suffix = toolText("补充 · 已发送", "Update · sent")
            case .failed: suffix = toolText("补充 · 发送未确认，可复制重发", "Update · unconfirmed; copy to resend")
            case .cancelled: suffix = toolText("补充 · 已取消", "Update · cancelled")
            }
        } else if message.endedForSteering == true { suffix = toolText("已转入补充后的回答", "Continued with your update") }
        else { suffix = message.status == .complete ? "" : message.status == .streaming ? "正在回答" : message.status == .interrupted ? "已停止" : "未完成" }
        let title = name + (suffix.isEmpty ? "" : " · " + suffix)
        if caption.stringValue != title { caption.stringValue = title }
        let hidesContext = message.context.isEmpty || message.role == .user
        if context.isHidden != hidesContext { context.isHidden = hidesContext }
        let contextText = "已附带上下文 · \(message.context.utf8.count) 字节"
        if context.stringValue != contextText { context.stringValue = contextText }
        let hidesFooter = message.role == .user || message.status == .streaming || message.text.isEmpty
        if footer.isHidden != hidesFooter { footer.isHidden = hidesFooter }
        if message.role == .user {
            if userSurface == nil {
                clearBody(); let content = NSStackView(views: [userText, userFiles]); content.orientation = .vertical; content.alignment = .leading; content.spacing = 5; content.detachesHiddenViews = true
                userText.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true; userFiles.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
                let surface = AIMessageRow.surface(content, accent: true); userSurface = surface; append(surface)
            }
            if userText.stringValue != message.text { userText.stringValue = message.text }
            userFiles.update(message.attachments ?? [])
            return
        }
        if userSurface != nil { clearBody(); userSurface = nil }
        var parts: [Part] = []
        let waitingForText = message.text.isEmpty && message.status == .streaming
        for part in AIMessagePart.parse(waitingForText ? toolText("正在思考…", "Thinking…") : message.text) {
            switch part {
            case .text(let value):
                for section in AIMarkdownSection.parse(value) {
                    switch section {
                    case .text(let value):
                        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { parts.append(.text(text)) }
                    case .table(let table): parts.append(.table(table))
                    }
                }
            case .code(let code): parts.append(.code(code))
            }
        }
        while blocks.count > parts.count { let old = blocks.removeLast(); body.removeArrangedSubview(old.view); old.view.removeFromSuperview() }
        for (index, part) in parts.enumerated() {
            if !blocks.indices.contains(index) || blocks[index].kind != part.kind {
                if blocks.indices.contains(index) { let old = blocks.remove(at: index); body.removeArrangedSubview(old.view); old.view.removeFromSuperview() }
                let next: Block
                switch part {
                case .text:
                    let field = AIResponseTextField(wrappingLabelWithString: ""); field.isSelectable = true
                    field.identifier = .init("Docklark.AI.ResponseText")
                    next = .init(kind: part.kind, view: field, renderer: AIStreamingMarkdownRenderer())
                case .table(let table): next = .init(kind: part.kind, view: AIResultTableView(table, allowsExport: message.status != .streaming), renderer: nil)
                case .code: next = .init(kind: part.kind, view: AICodeMessageView(stage: stage, save: save, execute: execute), renderer: nil)
                }
                blocks.insert(next, at: index); body.insertArrangedSubview(next.view, at: index)
                next.view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
            }
            let block = blocks[index]
            switch part {
            case .text(let text):
                if block.part != part, let field = block.view as? NSTextField, let renderer = block.renderer {
                    let selection = (field.currentEditor() as? NSTextView)?.selectedRange()
                    field.attributedStringValue = renderer.render(text)
                    if let selection, let editor = field.currentEditor() as? NSTextView { editor.setSelectedRange(NSIntersectionRange(selection, NSRange(location: 0, length: editor.string.utf16.count))) }
                }
            case .table(let table): (block.view as? AIResultTableView)?.update(table, allowsExport: message.status != .streaming)
            case .code(let code): (block.view as? AICodeMessageView)?.update(code, message: message)
            }
            blocks[index].part = part
        }
    }
    private func clearBody() { for view in body.arrangedSubviews { body.removeArrangedSubview(view); view.removeFromSuperview() }; blocks = [] }
    private func append(_ view: NSView) { body.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
}

@MainActor
private final class AICodeMessageView: NSView {
    private let root = NSStackView(), tools = NSStackView()
    private let language = NSTextField(labelWithString: ""), code = AIResponseTextField(wrappingLabelWithString: "")
    private var block: AICodeBlock?, message: AIMessage?
    private var insert: ActionButton!, run: ActionButton!, saveRow: NSStackView!
    init(stage: @escaping (String, AIMessage) -> Void, save: @escaping (String) -> Void, execute: @escaping (String, AIMessage) -> Void) {
        super.init(frame: .zero)
        language.font = .monospacedSystemFont(ofSize: 10, weight: .medium); language.textColor = .secondaryLabelColor
        code.isSelectable = true; code.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        let copy = ActionButton(toolText("复制", "Copy")) { [weak self] in if let value = self?.block?.text { AIMessageRow.copy(value) } }
        insert = ActionButton("填入命令框") { [weak self] in if let self, let block, let message { stage(block.text, message) } }
        insert.identifier = .init("Docklark.AI.StageCommand")
        run = ActionButton("执行…") { [weak self] in if let self, let block, let message { execute(block.text, message) } }
        run.identifier = .init("Docklark.AI.ExecuteCommand")
        for view in [language, NSView(), copy, insert!, run!] { tools.addArrangedSubview(view) }
        tools.spacing = 4; tools.detachesHiddenViews = true
        for button in [copy, insert!, run!] { button.controlSize = .small }
        let boxBody = NSStackView(views: [tools, code]); boxBody.orientation = .vertical; boxBody.alignment = .leading; boxBody.spacing = 7
        for child in boxBody.arrangedSubviews { child.widthAnchor.constraint(equalTo: boxBody.widthAnchor).isActive = true }
        let saveButton = ActionButton("存为快捷命令") { [weak self] in if let value = self?.block?.text { save(value) } }
        saveButton.controlSize = .small; saveButton.isBordered = false
        saveRow = NSStackView(views: [saveButton, NSView()])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 9; root.detachesHiddenViews = true
        for view in [AIMessageRow.surface(boxBody), saveRow!] { root.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func update(_ block: AICodeBlock, message: AIMessage) {
        self.block = block; self.message = message
        let title = block.language.isEmpty ? "text" : block.language
        if language.stringValue != title { language.stringValue = title }
        if code.stringValue != block.text { code.stringValue = block.text }
        let complete = message.status == .complete
        let executable = complete && block.isShell && (try? AICommandPolicy.validate(block.text)) != nil
        if insert.isHidden != !executable { insert.isHidden = !executable }
        if run.isHidden != !executable { run.isHidden = !executable }
        let hidesSave = !complete || !block.isShell
        if saveRow.isHidden != hidesSave { saveRow.isHidden = hidesSave }
    }
}
