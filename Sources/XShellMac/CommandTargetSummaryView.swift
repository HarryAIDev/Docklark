import AppKit
import SessionCore

@MainActor
final class CommandTargetSummaryView: NSView {
    let countLabel = NSTextField(labelWithString: "")
    let factsLabel = NSTextField(labelWithString: "")
    let namesLabel = NSTextField(labelWithString: "")
    let foldersRow = NSStackView()
    let showAllButton = ActionButton(toolText("查看全部", "All targets")) {}
    let exitButton = ActionButton(toolText("退出批量", "Exit broadcast")) {}
    private var presentation: CommandTargetPresentation?
    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = .init("Docklark.CommandTargets.Summary")
        let row = NSStackView(views: [countLabel, foldersRow, factsLabel, namesLabel, showAllButton, exitButton])
        row.alignment = .centerY; row.spacing = 8; row.detachesHiddenViews = true
        foldersRow.spacing = 8; foldersRow.alignment = .centerY
        row.setClippingResistancePriority(.defaultLow, for: .horizontal)
        foldersRow.setClippingResistancePriority(.defaultLow, for: .horizontal)
        for label in [countLabel, factsLabel, namesLabel] { label.font = .systemFont(ofSize: 11); label.lineBreakMode = .byTruncatingMiddle }
        countLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        namesLabel.textColor = .secondaryLabelColor
        namesLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        namesLabel.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        factsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for button in [showAllButton, exitButton] {
            button.font = .systemFont(ofSize: 11); button.controlSize = .small
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.hoverFeedback.enabled = true
        }
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        showAllButton.identifier = .init("Docklark.CommandTargets.ShowAll")
        exitButton.identifier = .init("Docklark.CommandTargets.Exit")
        showAllButton.setAccessibilityLabel(toolText("查看完整发送目标名单", "View all command recipients"))
        exitButton.setAccessibilityLabel(toolText("退出批量并恢复当前激活会话", "Exit broadcast and use the active session"))
        pin(row, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func update(_ value: CommandTargetPresentation) {
        presentation = value
        countLabel.stringValue = toolText("发送至 \(value.entries.count) 个会话", "To \(value.entries.count) sessions")
        countLabel.textColor = value.canSend ? .labelColor : .systemOrange
        foldersRow.arrangedSubviews.forEach { foldersRow.removeArrangedSubview($0); $0.removeFromSuperview() }
        for folder in value.folders.prefix(3) {
            let badge = FolderColorStyle.label(ConnectionFolder.displayPath(folder.path) + " \(folder.count)", color: folder.color)
            let width = badge.widthAnchor.constraint(lessThanOrEqualToConstant: 170)
            width.priority = .defaultHigh; width.isActive = true
            foldersRow.addArrangedSubview(badge)
        }
        namesLabel.stringValue = value.entries.prefix(2).map(\.name).joined(separator: "、") +
            (value.entries.count > 2 ? toolText(" 等 \(value.entries.count) 个", " +\(value.entries.count - 2)") : "")
        toolTip = value.details; namesLabel.toolTip = value.details
        setAccessibilityLabel(countLabel.stringValue + "\n" + value.details)
        updateCompactPresentation(); needsLayout = true
    }
    override func layout() { updateCompactPresentation(); super.layout() }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize); updateCompactPresentation()
    }
    private func updateCompactPresentation() {
        guard let presentation else { return }
        let compact = bounds.width < 700
        if foldersRow.isHidden != compact { foldersRow.isHidden = compact }
        if namesLabel.isHidden != (bounds.width < 1000) { namesLabel.isHidden = bounds.width < 1000 }
        var facts: [String] = []
        if compact || presentation.folders.count > 3 { facts.append(toolText("\(presentation.folders.count) 目录", "\(presentation.folders.count) folders")) }
        if presentation.windowCount > 1 { facts.append(toolText("跨 \(presentation.windowCount) 窗口", "\(presentation.windowCount) windows")) }
        if presentation.blockedCount > 0 { facts.append(toolText("\(presentation.blockedCount) 个不可发送", "\(presentation.blockedCount) unavailable")) }
        let text = facts.joined(separator: " · ")
        if factsLabel.stringValue != text { factsLabel.stringValue = text }
        factsLabel.textColor = presentation.blockedCount > 0 ? .systemOrange : .secondaryLabelColor
        let show = compact ? toolText("查看", "Targets") : toolText("查看全部", "All targets")
        let exit = compact ? "×" : toolText("退出批量", "Exit broadcast")
        if showAllButton.title != show { showAllButton.title = show }
        if exitButton.title != exit { exitButton.title = exit }
    }
}
