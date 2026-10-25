import AppKit
import SessionCore

/// Resizable native editors share one modal host; ordinary editing is not a warning alert.
@MainActor
final class WorkbenchForm: NSWindowController, NSWindowDelegate {
    let body = NSStackView()
    let errorLabel = NSTextField(wrappingLabelWithString: "")
    var validate: (() throws -> Void)?
    private var result = false
    init(title: String, size: NSSize = NSSize(width: 720, height: 520)) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window); window.title = title; window.isReleasedWhenClosed = false; window.delegate = self
        window.minSize = NSSize(width: min(580, size.width), height: min(380, size.height))
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 12
        errorLabel.textColor = .systemRed; errorLabel.font = .systemFont(ofSize: 12)
        let save = ActionButton(toolText("保存", "Save")) { [weak self] in self?.accept() }; save.keyEquivalent = "\r"
        let cancel = ActionButton(toolText("取消", "Cancel")) { [weak self] in self?.finish(false) }; cancel.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [errorLabel, NSView(), cancel, save]); buttons.spacing = 8
        let root = NSStackView(views: [body, buttons]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 16
        pin(root, to: window.contentView!, inset: 20)
        for view in [body, buttons] { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        body.setContentHuggingPriority(.defaultLow, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError("Use init(title:)") }
    func run() -> Bool { window?.center(); showWindow(nil); if let window { NSApp.runModal(for: window) }; window?.orderOut(nil); return result }
    func windowShouldClose(_ sender: NSWindow) -> Bool { finish(false); return false }
    private func accept() {
        do { try validate?(); finish(true) } catch { errorLabel.stringValue = error.localizedDescription }
    }
    private func finish(_ result: Bool) { self.result = result; NSApp.stopModal(); window?.orderOut(nil) }
    func addRow(_ title: String, _ control: NSView) {
        let caption = label(title); caption.widthAnchor.constraint(equalToConstant: L10n.language == .english ? 156 : 112).isActive = true
        let row = NSStackView(views: [caption, control]); row.spacing = 10; row.alignment = .centerY
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        body.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
    }
    @discardableResult
    func addText(_ text: NSTextView, height: CGFloat = 140) -> NSScrollView {
        text.isRichText = false; text.allowsUndo = true; text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false; text.autoresizingMask = .width
        text.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView(); scroll.documentView = text; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: height).isActive = true
        body.addArrangedSubview(scroll); scroll.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        return scroll
    }
}

@MainActor
final class TextRuleEditor: NSObject, NSTextViewDelegate, NSTextFieldDelegate {
    private let form: WorkbenchForm
    private let name = NSTextField(), pattern = NSTextField()
    private let regex = NSButton(checkboxWithTitle: toolText("正则表达式", "Regular expression"), target: nil, action: nil)
    private let caseSensitive = NSButton(checkboxWithTitle: toolText("区分大小写", "Case sensitive"), target: nil, action: nil)
    private let foreground: ColorValueEditor
    private let background: ColorValueEditor
    private let useBackground = NSButton(checkboxWithTitle: toolText("覆盖背景色", "Override background"), target: nil, action: nil)
    private let preview = NSTextView()
    private let current: TerminalTextRule
    private let enabled = NSButton(checkboxWithTitle: toolText("启用", "Enabled"), target: nil, action: nil)
    private let cooldown = NSTextField()
    init(_ rule: TerminalTextRule, alert: Bool = false) {
        current = rule; form = WorkbenchForm(title: toolText("匹配规则", "Matching rule"), size: NSSize(width: 720, height: 560))
        foreground = ColorValueEditor(rule.foreground); background = ColorValueEditor(rule.background ?? 0x773333)
        super.init()
        name.stringValue = rule.name; pattern.stringValue = rule.pattern
        regex.state = rule.regularExpression ? .on : .off; caseSensitive.state = rule.caseSensitive ? .on : .off
        useBackground.state = rule.background == nil ? .off : .on
        enabled.state = rule.enabled ? .on : .off; cooldown.stringValue = String(Int(rule.cooldown))
        form.addRow(toolText("名称", "Name"), name); form.addRow(toolText("匹配文本", "Pattern"), pattern)
        form.addRow(toolText("选项", "Options"), NSStackView(views: [enabled, regex, caseSensitive]))
        if alert { form.addRow(toolText("冷却（秒）", "Cooldown (seconds)"), cooldown) }
        form.addRow(toolText("文字颜色", "Text color"), foreground)
        form.addRow(toolText("背景颜色", "Background"), NSStackView(views: [useBackground, background]))
        form.body.addArrangedSubview(label(toolText("实时预览（可输入测试文本）", "Live preview (editable sample text)"), small: true))
        form.addText(preview)
        preview.string = "INFO connected\nWARN slow response\nERROR connection failed\n中文日志 error 192.0.2.1"
        preview.delegate = self; pattern.delegate = self
        foreground.onChange = { [weak self] _ in self?.updatePreview() }; background.onChange = { [weak self] _ in self?.updatePreview() }
        for button in [regex, caseSensitive, useBackground] { button.target = self; button.action = #selector(updatePreview) }
        form.validate = { [weak self] in
            guard let self else { return }
            guard foreground.isValid, useBackground.state != .on || background.isValid else { throw ConfigurationError("无效颜色 / Invalid color") }
            try value().validate()
        }
        updatePreview()
    }
    private func value() -> TerminalTextRule {
        var next = current; next.name = name.stringValue; next.pattern = pattern.stringValue
        next.enabled = enabled.state == .on; next.cooldown = Double(cooldown.stringValue) ?? 0
        next.regularExpression = regex.state == .on; next.caseSensitive = caseSensitive.state == .on
        next.foreground = foreground.rgb ?? current.foreground; next.background = useBackground.state == .on ? background.rgb : nil
        return next
    }
    func run() -> TerminalTextRule? { form.run() ? value() : nil }
    func controlTextDidChange(_ obj: Notification) { updatePreview() }
    func textDidChange(_ notification: Notification) { updatePreview() }
    @objc private func updatePreview() {
        guard let storage = preview.textStorage else { return }
        let text = preview.string; storage.setAttributes([.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.labelColor], range: NSRange(text.startIndex..., in: text))
        guard let expression = try? value().compiled() else { form.errorLabel.stringValue = toolText("正则表达式无效", "Invalid regular expression"); return }
        form.errorLabel.stringValue = ""
        for range in BoundedTextMatcher.ranges(expression, in: text) {
            storage.addAttribute(.foregroundColor, value: color(value().foreground), range: range)
            if let background = value().background { storage.addAttribute(.backgroundColor, value: color(background), range: range) }
        }
    }
    private func color(_ rgb: UInt32) -> NSColor { NSColor(srgbRed: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255, alpha: 1) }
}

@MainActor
enum WorkbenchEditors {
    static func highlightSet(_ current: TerminalRuleSet?) -> TerminalRuleSet? {
        var value = current ?? TerminalRuleSet(name: toolText("新规则集", "New highlight set"))
        let form = WorkbenchForm(title: toolText("高亮规则集", "Highlight set"), size: NSSize(width: 780, height: 580))
        let name = NSTextField(string: value.name); form.addRow(toolText("名称", "Name"), name)
        let picker = NSPopUpButton(); picker.setAccessibilityLabel(toolText("规则顺序", "Rule order"))
        func reload(_ index: Int = 0) { picker.removeAllItems(); picker.addItems(withTitles: value.rules.map { $0.name + "  ·  " + $0.pattern }); if !value.rules.isEmpty { picker.selectItem(at: min(index, value.rules.count - 1)) } }
        reload(); form.addRow(toolText("规则（先者优先）", "Rules (first wins)"), picker)
        let add = ActionButton(toolText("添加", "Add")) {
            if let rule = TextRuleEditor(TerminalTextRule(name: "ERROR", pattern: "ERROR")).run() { value.rules.append(rule); reload(value.rules.count - 1) }
        }
        let edit = ActionButton(toolText("编辑", "Edit")) {
            let index = picker.indexOfSelectedItem
            if value.rules.indices.contains(index), let rule = TextRuleEditor(value.rules[index]).run() { value.rules[index] = rule; reload(index) }
        }
        let remove = ActionButton(toolText("移除", "Remove")) { let index = picker.indexOfSelectedItem; if value.rules.indices.contains(index) { value.rules.remove(at: index); reload() } }
        let up = ActionButton("↑") { let index = picker.indexOfSelectedItem; if index > 0 { value.rules.swapAt(index, index - 1); reload(index - 1) } }
        let down = ActionButton("↓") { let index = picker.indexOfSelectedItem; if index >= 0, index + 1 < value.rules.count { value.rules.swapAt(index, index + 1); reload(index + 1) } }
        form.body.addArrangedSubview(NSStackView(views: [add, edit, remove, up, down]))
        let description = NSTextView(); description.isEditable = false
        description.string = toolText("规则只影响终端显示，复制和日志内容保持原文。查找和鼠标选择显示在规则之上。每条规则可单独预览；列表上方的规则优先。", "Rules decorate terminal text without changing copied text or transcripts. Find and selection take precedence. Preview each rule before saving; earlier rules win.")
        form.addText(description)
        form.validate = { value.name = name.stringValue; var config = WorkbenchConfiguration(); config.highlightSets = [value]; try config.validate() }
        return form.run() ? value : nil
    }
    static func workflow(_ current: TerminalWorkflow?) -> TerminalWorkflow? {
        var value = current ?? TerminalWorkflow(name: toolText("新流程", "New workflow"))
        let form = WorkbenchForm(title: toolText("步骤式流程", "Step workflow"), size: NSSize(width: 800, height: 600))
        let name = NSTextField(string: value.name); form.addRow(toolText("名称", "Name"), name)
        let picker = NSPopUpButton(); let preview = NSTextView(); preview.isEditable = false
        func reload(_ index: Int = 0) {
            picker.removeAllItems(); picker.addItems(withTitles: value.steps.enumerated().map { "\($0.offset + 1). " + title($0.element.kind) + " · " + String($0.element.text.prefix(70)) })
            if !value.steps.isEmpty { picker.selectItem(at: min(index, value.steps.count - 1)) }
            preview.string = value.steps.enumerated().map { "\($0.offset + 1). " + title($0.element.kind) + " (\(Int($0.element.timeout))s)\n" + $0.element.text }.joined(separator: "\n\n")
        }
        form.addRow(toolText("步骤", "Step"), picker)
        let add = ActionButton(toolText("添加步骤", "Add step")) { if let step = editStep(nil) { value.steps.append(step); reload(value.steps.count - 1) } }
        let edit = ActionButton(toolText("编辑", "Edit")) { let index = picker.indexOfSelectedItem; if value.steps.indices.contains(index), let step = editStep(value.steps[index]) { value.steps[index] = step; reload(index) } }
        let remove = ActionButton(toolText("移除", "Remove")) { let index = picker.indexOfSelectedItem; if value.steps.indices.contains(index) { value.steps.remove(at: index); reload() } }
        let up = ActionButton("↑") { let index = picker.indexOfSelectedItem; if index > 0 { value.steps.swapAt(index, index - 1); reload(index - 1) } }
        let down = ActionButton("↓") { let index = picker.indexOfSelectedItem; if index >= 0, index + 1 < value.steps.count { value.steps.swapAt(index, index + 1); reload(index + 1) } }
        form.body.addArrangedSubview(NSStackView(views: [add, edit, remove, up, down])); form.addText(preview); reload()
        form.validate = { value.name = name.stringValue; try value.validate() }
        return form.run() ? value : nil
    }
    static func title(_ kind: WorkflowStep.Kind) -> String {
        switch kind {
        case .send: toolText("仅发送文本", "Send text")
        case .execute: toolText("执行命令", "Execute command")
        case .waitText: toolText("等待文本", "Wait for text")
        case .waitRegex: toolText("等待正则", "Wait for regex")
        case .input: toolText("等待敏感输入", "Prompt for sensitive input")
        case .pause: toolText("暂停", "Pause")
        }
    }
    private static func editStep(_ existing: WorkflowStep?) -> WorkflowStep? {
        var value = existing ?? WorkflowStep(.waitText)
        let form = WorkbenchForm(title: toolText("流程步骤", "Workflow step"))
        let kind = NSPopUpButton(); kind.addItems(withTitles: WorkflowStep.Kind.allCases.map(title)); kind.selectItem(at: WorkflowStep.Kind.allCases.firstIndex(of: value.kind) ?? 0)
        let timeout = NSTextField(string: String(Int(value.timeout))), text = NSTextView(); text.string = value.text
        let confirmation = NSButton(checkboxWithTitle: toolText("危险操作：发送前再次确认", "Dangerous action: confirm before sending"), target: nil, action: nil)
        confirmation.state = value.requiresConfirmation == true ? .on : .off
        form.addRow(toolText("动作", "Action"), kind); form.addRow(toolText("超时（秒）", "Timeout (seconds)"), timeout)
        form.body.addArrangedSubview(confirmation)
        form.body.addArrangedSubview(label(toolText("文本／命令／匹配条件／输入提示；敏感值运行时填写", "Text / command / pattern / prompt; sensitive values are entered at run time"), small: true)); form.addText(text)
        form.validate = {
            value.kind = WorkflowStep.Kind.allCases[kind.indexOfSelectedItem]; value.text = text.string; value.timeout = Double(timeout.stringValue) ?? 0
            value.requiresConfirmation = confirmation.state == .on
            try TerminalWorkflow(name: "Step", steps: [value]).validate()
        }
        return form.run() ? value : nil
    }
}
