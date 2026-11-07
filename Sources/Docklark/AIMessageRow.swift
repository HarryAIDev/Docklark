import AppKit
import SessionCore

@MainActor
final class AIMessageRow: NSView {
    private let root = NSStackView()
    private var message: AIMessage?
    private var expanded = false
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
    private static func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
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
        root.arrangedSubviews.forEach { root.removeArrangedSubview($0); $0.removeFromSuperview() }
        if let record = message.toolRecord { tool(record, message: message); return }
        let caption = message.role == .user ? toolText("你", "You") : (message.providerName ?? "AI") + (message.model.map { " · " + $0 } ?? "")
        let title = NSTextField(labelWithString: caption + (message.status == .complete ? "" : " · " + (message.status == .streaming ? "正在回答" : message.status == .interrupted ? "已停止" : "未完成")))
        title.font = .systemFont(ofSize: 10, weight: .medium); title.textColor = .secondaryLabelColor
        add(title)
        if message.role == .user {
            let body = NSTextField(wrappingLabelWithString: message.text); body.isSelectable = true; body.font = .systemFont(ofSize: 13)
            add(Self.surface(body, accent: true)); return
        }
        for part in AIMessagePart.parse(AIContextPolicy.bounded(message.text.isEmpty ? "正在思考…" : message.text, maximumBytes: 65536)) {
            switch part {
            case .text(let text):
                for section in AIMarkdownSection.parse(text) {
                    switch section {
                    case .text(let value):
                        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                        let body = NSTextField(wrappingLabelWithString: ""); body.isSelectable = true
                        body.attributedStringValue = AIMarkdownRenderer.render(value.trimmingCharacters(in: .whitespacesAndNewlines)); add(body)
                    case .table(let value): add(AIResultTableView(value, allowsExport: message.status != .streaming))
                    }
                }
            case .code(let block):
                let body = NSStackView(); body.orientation = .vertical; body.alignment = .leading; body.spacing = 7
                let language = NSTextField(labelWithString: block.language.isEmpty ? "text" : block.language)
                language.font = .monospacedSystemFont(ofSize: 10, weight: .medium); language.textColor = .secondaryLabelColor
                let copy = ActionButton(toolText("复制", "Copy")) { Self.copy(block.text) }
                copy.controlSize = .small
                let tools = NSStackView(views: [language, NSView(), copy]); tools.spacing = 4
                if message.status == .complete, block.isShell, (try? AICommandPolicy.validate(block.text)) != nil {
                    let insert = ActionButton("填入命令框") { [weak self] in self?.stage(block.text, message) }; insert.identifier = .init("Docklark.AI.StageCommand")
                    let run = ActionButton("执行…") { [weak self] in self?.execute(block.text, message) }; run.identifier = .init("Docklark.AI.ExecuteCommand")
                    for button in [insert, run] { button.controlSize = .small; tools.addArrangedSubview(button) }
                }
                body.addArrangedSubview(tools)
                let code = NSTextField(wrappingLabelWithString: block.text); code.isSelectable = true; code.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                body.addArrangedSubview(code)
                for child in body.arrangedSubviews { child.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
                add(Self.surface(body))
                if block.isShell, message.status == .complete {
                    let save = ActionButton("存为快捷命令") { [weak self] in self?.save(block.text) }
                    save.controlSize = .small; save.isBordered = false
                    add(NSStackView(views: [save, NSView()]))
                }
            }
        }
        if !message.context.isEmpty {
            let context = NSTextField(labelWithString: "已附带上下文 · \(message.context.utf8.count) 字节"); context.font = .systemFont(ofSize: 10); context.textColor = .secondaryLabelColor; add(context)
        }
        if message.status != .streaming {
            let copy = ActionButton("复制回答") { Self.copy(message.text) }
            let export = ActionButton("导出回答…") { [weak self] in Self.export(message.text, name: "Docklark-AI.md", window: self?.window) }
            for button in [copy, export] { button.controlSize = .small; button.isBordered = false; button.contentTintColor = .secondaryLabelColor }
            let footer = NSStackView(views: [copy, export, NSView()]); footer.spacing = 10
            add(footer)
        }
    }
    private func tool(_ record: AIToolRecord, message: AIMessage) {
        let names = ["get_terminal_context": "终端环境", "get_environment": "系统信息", "list_directory": "查看目录", "read_text": "读取文本", "read_log": "查看日志", "get_disk_usage": "磁盘空间", "get_resources": "资源状态", "get_processes": "运行进程", "get_services": "运行服务", "get_listening_ports": "监听端口", "get_network": "网络状态", "get_containers": "容器状态", "run_readonly_command": "查询命令", "propose_command": "执行命令"]
        let body = NSStackView(); body.orientation = .vertical; body.alignment = .leading; body.spacing = 7
        let title: String
        if record.name == "run_readonly_command" || record.name == "propose_command", !record.command.isEmpty { title = "$ " + record.command.replacingOccurrences(of: "\n", with: " ") }
        else { title = names[record.name] ?? record.name }
        let toggle = ActionButton(title) { [weak self] in guard let self else { return }; expanded.toggle(); render() }
        toggle.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        toggle.imagePosition = .imageLeading; toggle.isBordered = false; toggle.alignment = .left
        toggle.font = .monospacedSystemFont(ofSize: 11, weight: .regular); toggle.cell?.lineBreakMode = .byTruncatingTail
        toggle.setAccessibilityLabel((names[record.name] ?? record.name) + " · " + record.state + " · 展开执行结果")
        toggle.identifier = .init("Docklark.AI.Tool." + record.name)
        let success = record.state.hasPrefix("完成"), failed = message.status == .failed || record.state.contains("失败") || record.approvalDenied == true
        let icon = NSImageView(image: NSImage(systemSymbolName: success ? "checkmark.circle.fill" : failed ? "exclamationmark.circle" : "clock", accessibilityDescription: record.state)!)
        icon.contentTintColor = success ? .systemGreen : failed ? .systemOrange : .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 15).isActive = true
        let header = NSStackView(views: [toggle, icon]); header.spacing = 6
        toggle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        body.addArrangedSubview(header)
        let state = NSTextField(labelWithString: record.state + " · " + record.directory)
        state.identifier = .init("Docklark.AI.ToolState." + record.name)
        state.font = .systemFont(ofSize: 10); state.textColor = .secondaryLabelColor; state.lineBreakMode = .byTruncatingMiddle
        state.toolTip = (message.target?.endpoint ?? "") + "\n" + record.directory
        body.addArrangedSubview(state)
        if expanded {
            let target = NSTextField(wrappingLabelWithString: (message.target?.endpoint ?? "") + "\n" + record.directory)
            target.font = .systemFont(ofSize: 11); target.isSelectable = true; body.addArrangedSubview(target)
            let output = NSTextView(); output.isEditable = false; output.isRichText = false
            output.identifier = .init("Docklark.AI.ToolOutput." + record.name); output.setAccessibilityLabel((names[record.name] ?? record.name) + "执行结果")
            output.font = .monospacedSystemFont(ofSize: 11, weight: .regular); output.string = record.output.isEmpty ? "尚未收到输出" : record.output
            output.isVerticallyResizable = true; output.autoresizingMask = [.width]; output.textContainer?.widthTracksTextView = true
            let scroll = NSScrollView(); scroll.documentView = output; scroll.hasVerticalScroller = true
            scroll.heightAnchor.constraint(equalToConstant: min(240, max(48, CGFloat(output.string.components(separatedBy: "\n").count) * 16))).isActive = true
            body.addArrangedSubview(scroll)
            let copy = ActionButton("复制结果") { Self.copy(record.output) }
            let command = ActionButton("查看执行命令") {
                let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 560, height: 300))
                text.isEditable = false; text.isRichText = false; text.font = .monospacedSystemFont(ofSize: 11, weight: .regular); text.string = record.command
                let scroll = NSScrollView(frame: text.frame); scroll.documentView = text; scroll.hasVerticalScroller = true
                let alert = NSAlert(); alert.messageText = "实际执行命令"; alert.accessoryView = scroll; alert.addButton(withTitle: "关闭"); alert.runModal()
            }
            copy.controlSize = .small; command.controlSize = .small
            body.addArrangedSubview(NSStackView(views: [copy, command, NSView()]))
        }
        for child in body.arrangedSubviews { child.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        add(Self.surface(body))
    }
}

@MainActor
final class AIResultTableView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let result: AIMarkdownTable
    private let table = NSTableView()
    private let scroll = AIResultScrollView()
    private var fittedWidth: CGFloat = -1
    init(_ result: AIMarkdownTable, allowsExport: Bool = true) {
        self.result = result; super.init(frame: .zero)
        table.dataSource = self; table.delegate = self; table.rowHeight = 30; table.style = .fullWidth
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.identifier = .init("Docklark.AI.ResultTable"); table.setAccessibilityLabel("AI 查询结果表格")
        for (i, title) in result.headers.enumerated() {
            let column = NSTableColumn(identifier: .init(String(i))); column.title = title; column.width = 130; column.minWidth = 90; table.addTableColumn(column)
        }
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: min(260, CGFloat(min(100, result.rows.count)) * 30 + 42)).isActive = true
        let copy = ActionButton("复制表格") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(result.tsv, forType: .string) }
        let export = ActionButton("导出 CSV…") { [weak self] in AIMessageRow.export(result.csv, name: "Docklark-AI.csv", window: self?.window) }
        copy.controlSize = .small; export.controlSize = .small
        copy.isEnabled = allowsExport; export.isEnabled = allowsExport
        let tools = NSStackView(views: [NSView(), copy, export]); tools.spacing = 6
        let root = NSStackView(views: [tools, scroll]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 4; root.distribution = .fill
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self)
        scroll.onLayout = { [weak self] in self?.fitColumns() }
        if result.rows.count > 100 { let note = NSTextField(wrappingLabelWithString: "显示前 100 行，复制和导出包含全部结果。"); note.font = .systemFont(ofSize: 10); root.addArrangedSubview(note); note.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    override func layout() {
        super.layout()
        fitColumns()
    }
    private func fitColumns() {
        let width = scroll.contentView.bounds.width
        guard width > 0, abs(width - fittedWidth) > 1 else { return }; fittedWidth = width
        let gaps = table.intercellSpacing.width * CGFloat(result.headers.count + 1)
        let columnWidth = max(90, (width - gaps) / CGFloat(max(1, result.headers.count)))
        for column in table.tableColumns { column.width = columnWidth }
        table.setFrameSize(NSSize(width: max(width, columnWidth * CGFloat(result.headers.count) + gaps), height: table.frame.height))
    }
    func numberOfRows(in tableView: NSTableView) -> Int { min(100, result.rows.count) }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let i = column.flatMap({ Int($0.identifier.rawValue) }), result.rows[row].indices.contains(i) else { return nil }
        let value = result.rows[row][i]
        let label = NSTextField(labelWithString: ""); let rendered = AIMarkdownRenderer.render(value)
        label.attributedStringValue = rendered.length > 0 ? rendered.attributedSubstring(from: NSRange(location: 0, length: rendered.length - 1)) : rendered
        label.lineBreakMode = .byTruncatingTail; label.toolTip = value; label.isSelectable = true
        return label
    }
}

@MainActor
private final class AIResultScrollView: NSScrollView {
    var onLayout: (() -> Void)?
    override func layout() { super.layout(); onLayout?() }
    override func tile() { super.tile(); onLayout?() }
}

@MainActor
enum AIMarkdownRenderer {
    static func render(_ text: String) -> NSAttributedString {
        let output = NSMutableAttributedString(); var fence: String?
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let current = fence {
                if trimmed.hasPrefix(current), trimmed.allSatisfy({ $0 == current.first! }) { fence = nil; continue }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(while: { $0 == trimmed.first! })); continue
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
            output.append(rendered); output.append(NSAttributedString(string: "\n"))
        }
        return output
    }
}
