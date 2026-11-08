import AppKit
import SessionCore

/// A receipt stays the same view while queued, executing and finished. Opening
/// details never repeats the operation, and later updates keep the selection.
@MainActor
final class AIToolCallView: NSView {
    private let body = NSStackView()
    private let status = NSImageView()
    private let state = NSTextField(labelWithString: "")
    private lazy var toggle = ActionButton("") { [weak self] in self?.toggleDetails() }
    private var record: AIToolRecord?
    private var message: AIMessage?
    private(set) var isExpanded = false
    private var details: NSStackView?
    private var destination: NSTextField?
    private var arguments: AIToolTextBlock?
    private var result: AIToolTextBlock?
    private static let names = ["get_terminal_context": "终端环境", "get_environment": "系统信息", "list_directory": "查看目录", "read_text": "读取文本", "read_log": "查看日志", "get_disk_usage": "磁盘空间", "get_resources": "资源状态", "get_processes": "运行进程", "get_services": "运行服务", "get_listening_ports": "监听端口", "get_network": "网络状态", "get_containers": "容器状态", "run_readonly_command": "查询命令", "propose_command": "执行命令"]

    init() {
        super.init(frame: .zero)
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 7
        body.detachesHiddenViews = true
        toggle.isBordered = false; toggle.alignment = .left; toggle.imagePosition = .imageLeading
        toggle.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        toggle.cell?.lineBreakMode = .byTruncatingTail
        toggle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toggle.setContentHuggingPriority(.init(1), for: .horizontal)
        status.widthAnchor.constraint(equalToConstant: 15).isActive = true
        status.heightAnchor.constraint(equalToConstant: 15).isActive = true
        let header = NSStackView(views: [toggle, status]); header.spacing = 6; header.distribution = .fill
        append(header, to: body)
        state.font = .systemFont(ofSize: 10); state.textColor = .secondaryLabelColor
        state.lineBreakMode = .byTruncatingMiddle; append(state, to: body)
        pin(AIMessageRow.surface(body), to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func append(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    func update(_ record: AIToolRecord, message: AIMessage) {
        self.record = record; self.message = message
        let name = Self.names[record.name] ?? record.name
        toggle.title = record.commandTitle.hasPrefix("$ ") ? record.commandTitle : name
        toggle.toolTip = record.command.isEmpty ? name : record.command
        toggle.identifier = .init("Docklark.AI.Tool." + record.name)
        toggle.image = NSImage(systemSymbolName: isExpanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        toggle.setAccessibilityLabel(toggle.title + " · " + record.state + (isExpanded ? " · 收起执行详情" : " · 展开执行详情"))
        let success = record.state.hasPrefix("完成")
        let failed = message.status == .failed || record.state.contains("失败") || record.state.contains("需核验") || record.approvalDenied == true
        let cancelled = record.state.contains("未执行") && !failed
        status.image = NSImage(systemSymbolName: success ? "checkmark.circle.fill" : failed ? "exclamationmark.circle" : cancelled ? "minus.circle" : "clock", accessibilityDescription: record.state)
        status.contentTintColor = success ? .systemGreen : failed ? .systemOrange : .secondaryLabelColor
        state.stringValue = record.state + " · " + record.directory
        state.identifier = .init("Docklark.AI.ToolState." + record.name)
        state.toolTip = (message.target?.endpoint ?? "") + "\n" + record.directory
        updateDetails()
    }
    func toggleDetails() {
        var parent = superview
        while let view = parent {
            if let conversation = view as? AIConversationScrollView { conversation.pauseFollowing(); break }
            parent = view.superview
        }
        isExpanded.toggle()
        if isExpanded, details == nil { makeDetails() }
        details?.isHidden = !isExpanded
        if let record, let message { update(record, message: message) }
    }
    private func makeDetails() {
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        details = stack
        let target = NSTextField(wrappingLabelWithString: "")
        target.font = .systemFont(ofSize: 11); target.isSelectable = true; destination = target
        append(target, to: stack)
        append(section("参数 ARGUMENTS", copy: "复制参数") { [weak self] in
            guard let self, let record else { return }; AIMessageRow.copy(record.parametersJSON(target: message?.target))
        }, to: stack)
        let parameters = AIToolTextBlock(); arguments = parameters; append(parameters, to: stack)
        append(section("结果 RESULT", copy: "复制结果") { [weak self] in
            if let record = self?.record { AIMessageRow.copy(record.output) }
        }, to: stack)
        let output = AIToolTextBlock(); result = output; append(output, to: stack)
        let copy = ActionButton("复制命令") { [weak self] in
            if let record = self?.record { AIMessageRow.copy(record.executedCommand ?? record.command) }
        }
        copy.controlSize = .small; copy.identifier = .init("Docklark.AI.CopyToolCommand")
        copy.isHidden = record?.name == "get_terminal_context"
        append(NSStackView(views: [copy, NSView()]), to: stack)
        append(stack, to: body)
    }
    private func section(_ title: String, copy: String, action: @escaping () -> Void) -> NSView {
        let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: 10, weight: .medium); label.textColor = .secondaryLabelColor
        let button = ActionButton(copy, action: action); button.controlSize = .small
        let row = NSStackView(views: [label, NSView(), button]); row.spacing = 8
        return row
    }
    private func updateDetails() {
        guard let details, !details.isHidden, let record else { return }
        var location = "连接入口：" + (message?.target?.endpoint ?? "历史记录")
        if let actual = record.actualTarget { location += "\n实际目标：" + actual }
        location += "\n目录：" + record.directory
        if let exit = record.exitCode { location += " · 退出码：\(exit)" }
        if let elapsed = record.duration { location += String(format: " · 耗时：%.2f 秒", elapsed) }
        if record.outputTruncated == true { location += "\n采集输出已截断；完整输出仍可在终端查看。" }
        destination?.stringValue = location
        arguments?.setText(record.parametersJSON(target: message?.target), identifier: "Docklark.AI.ToolArguments." + record.name, label: "调用参数和完整命令")
        let empty: String
        if record.state.contains("未执行") { empty = "此操作未执行。" }
        else if record.state.hasPrefix("完成") { empty = "执行完成，无文本输出。" }
        else if record.state.contains("等待") { empty = "等待执行，尚无结果。" }
        else { empty = "尚未收到执行结果。" }
        result?.setText(record.output.isEmpty ? empty : record.output, identifier: "Docklark.AI.ToolOutput." + record.name, label: "执行结果")
    }
}

/// Text is never wrapped or vertically clipped. Horizontal overflow has its own
/// lane; the mouse wheel over either block still scrolls the conversation.
@MainActor
final class AIToolTextBlock: NSView {
    let textView = AIToolDetailTextView()
    private let scroll = AIToolDetailScrollView()
    private var height: NSLayoutConstraint!
    private var textWidth: CGFloat = 1
    private var textHeight: CGFloat = 32
    private var sizing = false
    init() {
        super.init(frame: .zero)
        textView.isEditable = false; textView.isRichText = false; textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular); textView.textColor = .labelColor
        textView.drawsBackground = false; textView.textContainerInset = NSSize(width: 8, height: 6)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isHorizontallyResizable = true; textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        scroll.documentView = textView; scroll.hasVerticalScroller = false
        scroll.onLayout = { [weak self] in self?.sizeContent() }
        pin(scroll, to: self)
        height = heightAnchor.constraint(equalToConstant: 32); height.isActive = true
        wantsLayer = true; layer?.cornerRadius = 5
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func setText(_ text: String, identifier: String, label: String) {
        textView.identifier = .init(identifier); textView.setAccessibilityLabel(label)
        guard textView.string != text else { return }
        let selection = textView.selectedRange(); textView.string = text
        textView.setSelectedRange(NSIntersectionRange(selection, NSRange(location: 0, length: textView.string.utf16.count)))
        let font = textView.font!
        let lines = text.components(separatedBy: .newlines)
        textWidth = ceil(lines.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0) + 18
        textHeight = max(32, ceil(CGFloat(lines.count) * (textView.layoutManager?.defaultLineHeight(for: font) ?? 14)) + 12)
        sizeContent()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateBackground() }
    private func updateBackground() { layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.5).cgColor }
    override func layout() { super.layout(); sizeContent(); updateBackground() }
    private func sizeContent() {
        guard !sizing, scroll.contentSize.width > 0 else { return }; sizing = true; defer { sizing = false }
        let overflow = textWidth > scroll.contentSize.width + 0.5
        scroll.hasHorizontalScroller = overflow
        let lane: CGFloat = overflow ? 14 : 0
        textView.textContainer?.containerSize = NSSize(width: max(textWidth, scroll.contentSize.width) - 16, height: .greatestFiniteMagnitude)
        textView.setFrameSize(NSSize(width: max(textWidth, scroll.contentSize.width), height: textHeight + lane))
        let total = textHeight + lane
        if height.constant != total { height.constant = total }
    }
}

@MainActor
final class AIToolDetailTextView: NSTextView {
    override func scrollWheel(with event: NSEvent) { enclosingScrollView?.scrollWheel(with: event) }
    override func mouseDown(with event: NSEvent) {
        var parent = superview
        while let view = parent {
            if let conversation = view as? AIConversationScrollView { conversation.pauseFollowing(); break }
            parent = view.superview
        }
        super.mouseDown(with: event)
    }
}

@MainActor
private final class AIToolDetailScrollView: AIOverlayScrollView {
    var onLayout: (() -> Void)?
    override func layout() { super.layout(); onLayout?() }
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
            var parent = superview
            while let current = parent {
                if let outer = current as? NSScrollView { outer.scrollWheel(with: event); return }
                parent = current.superview
            }
        }
        super.scrollWheel(with: event)
    }
}
