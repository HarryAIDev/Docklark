import AppKit
import SessionCore

enum WorkspaceRow: String, CaseIterable {
    case favorites, toolbar, tabs, monitor, quickCommands, composer
    var title: String { L10n.text("workspace.row." + rawValue) }
}

enum TabDisplayOption: String, CaseIterable {
    case numbers, status, terminalTitle
    var title: String { L10n.text("workspace.tab_display." + rawValue) }
}

@MainActor
final class WorkspaceViewPreferences {
    static let shared = WorkspaceViewPreferences()
    static let changed = Notification.Name("Docklark.WorkspaceViewPreferencesChanged")
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    var barLayout: WorkspaceBarLayout {
        guard let data = defaults.data(forKey: "Docklark.BarLayout"),
              let layout = try? JSONDecoder().decode(WorkspaceBarLayout.self, from: data), layout.isValid else { return WorkspaceBarLayout() }
        return layout
    }
    func setBarLayout(_ layout: WorkspaceBarLayout) {
        guard layout.isValid, layout != barLayout, let data = try? JSONEncoder().encode(layout) else { return }
        defaults.set(data, forKey: "Docklark.BarLayout"); notify()
    }
    func isVisible(_ row: WorkspaceRow) -> Bool {
        defaults.object(forKey: "Docklark.Row." + row.rawValue) as? Bool ?? true
    }
    func shows(_ option: TabDisplayOption) -> Bool {
        defaults.object(forKey: "Docklark.TabDisplay." + option.rawValue) as? Bool ?? (option != .terminalTitle)
    }
    func setVisible(_ row: WorkspaceRow, _ value: Bool) {
        guard isVisible(row) != value else { return }
        defaults.set(value, forKey: "Docklark.Row." + row.rawValue); notify()
    }
    func setShown(_ option: TabDisplayOption, _ value: Bool) {
        defaults.set(value, forKey: "Docklark.TabDisplay." + option.rawValue); notify()
    }
    func restoreDefaults() {
        defaults.removeObject(forKey: "Docklark.BarLayout")
        for row in WorkspaceRow.allCases { defaults.removeObject(forKey: "Docklark.Row." + row.rawValue) }
        for option in TabDisplayOption.allCases { defaults.removeObject(forKey: "Docklark.TabDisplay." + option.rawValue) }
        notify()
    }
    private func notify() { NotificationCenter.default.post(name: Self.changed, object: self) }
    func visibilityMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.text("workspace.function_rows")); menu.autoenablesItems = false
        for row in WorkspaceRow.allCases {
            let item = ActionMenuItem(row.title) { [weak self] in
                guard let self else { return }; self.setVisible(row, !self.isVisible(row))
            }
            item.state = isVisible(row) ? .on : .off; menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(L10n.text("workspace.restore_display")) { [weak self] in self?.restoreDefaults() })
        return menu
    }
    func tabDisplayMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.text("workspace.tab_display")); menu.autoenablesItems = false
        for option in TabDisplayOption.allCases {
            let item = ActionMenuItem(option.title) { [weak self] in
                guard let self else { return }; self.setShown(option, !self.shows(option))
            }
            item.state = shows(option) ? .on : .off; menu.addItem(item)
        }
        return menu
    }
}

@MainActor
final class WorkspaceContextView: WorkspaceBackgroundSurface {
    var contextMenuProvider: (() -> NSMenu)?
    override func menu(for event: NSEvent) -> NSMenu? { contextMenuProvider?() ?? super.menu(for: event) }
}

/// Shared hover treatment for icon buttons and popup buttons; never changes focus.
@MainActor
protocol WorkspaceHoverTarget: AnyObject {
    var hoverFeedback: ButtonHoverFeedback { get }
}

@MainActor
final class ButtonHoverFeedback {
    private weak var view: NSView?
    private var tracking: NSTrackingArea?
    private(set) var isHovered = false
    private var hasAppliedStyle = false
    var onStyleChanged: ((Bool) -> Void)?
    var reconcileHover: ((Bool) -> Void)?
    var enabled = true { didSet { updateTracking(); refresh() } }
    init(_ view: NSView) { self.view = view }
    func updateTracking() {
        guard let view else { return }
        if let tracking { view.removeTrackingArea(tracking) }
        tracking = nil
        guard enabled else { setHovered(false, animated: false); return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: view)
        view.addTrackingArea(area); tracking = area
        coordinatingBar?.reconcileButtonHover()
        reconcileHover?(false)
    }
    private var coordinatingBar: HorizontalBar? {
        var parent = view?.superview
        while let current = parent {
            if let bar = current as? HorizontalBar, bar.coordinatesButtonHover { return bar }
            parent = current.superview
        }
        return nil
    }
    func pointerChanged(inside: Bool) {
        if let bar = coordinatingBar { bar.reconcileButtonHover(animated: true) }
        else if let reconcileHover { reconcileHover(true) }
        else { setHovered(inside) }
    }
    func setHovered(_ value: Bool, animated: Bool = true) {
        guard isHovered != value || !animated else { return }
        isHovered = value; refresh(animated: animated)
    }
    func refresh(animated: Bool = true) {
        guard let view else { return }
        let active = enabled && isHovered && (view as? NSControl)?.isEnabled != false
        if let onStyleChanged { onStyleChanged(active); return }
        guard active || hasAppliedStyle else { return }
        if active { view.wantsLayer = true; view.layer?.cornerRadius = 5; hasAppliedStyle = true }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = active ? NSColor.labelColor.withAlphaComponent(0.13).cgColor : NSColor.clear.cgColor
            let old = view.layer?.presentation()?.backgroundColor ?? view.layer?.backgroundColor
            view.layer?.removeAnimation(forKey: "Docklark.Hover")
            if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let old {
                let animation = CABasicAnimation(keyPath: "backgroundColor")
                animation.fromValue = old; animation.toValue = color; animation.duration = 0.12
                view.layer?.add(animation, forKey: "Docklark.Hover")
            }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            view.layer?.backgroundColor = color
            CATransaction.commit()
        }
    }
}

@MainActor
class WorkspaceHoverPopUpButton: NSPopUpButton, WorkspaceHoverTarget, HoverTooltipTarget {
    lazy var hoverFeedback = ButtonHoverFeedback(self)
    lazy var tooltipFeedback = HoverTooltipFeedback(self)
    override var toolTip: String? {
        get { tooltipFeedback.text }
        set { super.toolTip = nil; tooltipFeedback.text = newValue }
    }
    override func accessibilityHelp() -> String? { super.accessibilityHelp() ?? toolTip }
    override func scrollWheel(with event: NSEvent) {
        if let row = enclosingScrollView as? HorizontalOverflowView, row.canScrollHorizontally { row.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }
    override var isEnabled: Bool { didSet { hoverFeedback.refresh() } }
    override func updateTrackingAreas() { super.updateTrackingAreas(); hoverFeedback.updateTracking(); tooltipFeedback.updateTracking() }
    override func mouseEntered(with event: NSEvent) { hoverFeedback.pointerChanged(inside: true) }
    override func mouseExited(with event: NSEvent) { hoverFeedback.pointerChanged(inside: false) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); hoverFeedback.refresh(); tooltipFeedback.invalidate() }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        tooltipFeedback.invalidate(); hoverFeedback.setHovered(false, animated: false); super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tooltipFeedback.updateTracking() }
    override func viewWillMove(toSuperview newSuperview: NSView?) { tooltipFeedback.invalidate(); super.viewWillMove(toSuperview: newSuperview) }
    override func viewDidHide() { super.viewDidHide(); tooltipFeedback.invalidate(); hoverFeedback.setHovered(false, animated: false) }
    override func mouseDown(with event: NSEvent) { HoverTooltipController.shared.dismiss(); super.mouseDown(with: event) }
}

@MainActor
class WorkspaceHoverButton: NSButton, WorkspaceHoverTarget, HoverTooltipTarget {
    var contextMenuProvider: (() -> NSMenu)?
    var presentContextMenu: (NSMenu, NSEvent, NSView) -> Void = { NSMenu.popUpContextMenu($0, with: $1, for: $2) }
    lazy var hoverFeedback = ButtonHoverFeedback(self)
    lazy var tooltipFeedback = HoverTooltipFeedback(self)
    override var toolTip: String? {
        get { tooltipFeedback.resolvedText }
        set { super.toolTip = nil; tooltipFeedback.text = newValue }
    }
    override func accessibilityHelp() -> String? { super.accessibilityHelp() ?? toolTip }
    override func scrollWheel(with event: NSEvent) {
        if let row = enclosingScrollView as? HorizontalOverflowView, row.canScrollHorizontally { row.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }
    override var isEnabled: Bool { didSet { hoverFeedback.refresh() } }
    override func updateTrackingAreas() { super.updateTrackingAreas(); hoverFeedback.updateTracking(); tooltipFeedback.updateTracking() }
    override func mouseEntered(with event: NSEvent) { hoverFeedback.pointerChanged(inside: true) }
    override func mouseExited(with event: NSEvent) { hoverFeedback.pointerChanged(inside: false) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); hoverFeedback.refresh(); tooltipFeedback.invalidate() }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        tooltipFeedback.invalidate(); hoverFeedback.setHovered(false, animated: false); super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tooltipFeedback.updateTracking() }
    override func viewWillMove(toSuperview newSuperview: NSView?) { tooltipFeedback.invalidate(); super.viewWillMove(toSuperview: newSuperview) }
    override func viewDidHide() { super.viewDidHide(); tooltipFeedback.invalidate(); hoverFeedback.setHovered(false, animated: false) }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenuProvider?() ?? super.menu(for: event) }
    private func showContextMenu(for event: NSEvent) -> Bool {
        guard let menu = contextMenuProvider?() else { return false }
        presentContextMenu(menu, event, self); return true
    }
    override func rightMouseDown(with event: NSEvent) {
        HoverTooltipController.shared.dismiss()
        if !showContextMenu(for: event) { super.rightMouseDown(with: event) }
    }
    override func mouseDown(with event: NSEvent) {
        HoverTooltipController.shared.dismiss()
        if event.modifierFlags.contains(.control), showContextMenu(for: event) { return }
        super.mouseDown(with: event)
    }
}
