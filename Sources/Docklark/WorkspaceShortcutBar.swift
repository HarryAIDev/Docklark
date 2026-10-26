import AppKit
import SessionCore

@MainActor
final class ShortcutStackView: NSStackView {
    override var isFlipped: Bool { true }
}

/// Reparents the same controls when docking; selection, menus and focus routing survive.
@MainActor
final class WorkspaceShortcutBar: WorkspaceBackgroundSurface {
    let barID: WorkspaceBarID
    let list: HorizontalBar
    let handle = ActionButton("") {}
    let tools: NSStackView
    let overflow: HorizontalOverflowView?
    private let horizontalContent: NSView
    private let verticalTools = NSStackView()
    private let leading: [NSView]
    private let trailing: [NSView]
    let horizontalHeight: CGFloat
    var minimumVerticalHeight: CGFloat { barID == .favorites ? 64 : 120 }
    private var horizontalConstraints: [NSLayoutConstraint] = []
    private var verticalConstraints: [NSLayoutConstraint] = []
    private(set) var isVertical = false

    init(id: WorkspaceBarID, list: HorizontalBar, leading: [NSView] = [], trailing: [NSView] = [],
         height: CGFloat, workspace: SessionWindowController) {
        barID = id; self.list = list; self.leading = leading; self.trailing = trailing; horizontalHeight = height
        tools = NSStackView(views: id == .favorites ? [] : leading + [list] + trailing)
        tools.orientation = .horizontal; tools.alignment = .centerY; tools.distribution = .fill; tools.spacing = 6
        tools.setClippingResistancePriority(.required, for: .horizontal)
        overflow = id == .favorites ? nil : HorizontalOverflowView(content: tools, height: height - 4)
        horizontalContent = overflow ?? list
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("Docklark.DockBar." + id.rawValue)
        handle.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
        handle.imagePosition = .imageOnly; handle.isBordered = false; handle.refusesFirstResponder = true
        handle.hoverFeedback.enabled = true
        handle.identifier = NSUserInterfaceItemIdentifier("Docklark.DockHandle." + id.rawValue)
        handle.toolTip = L10n.text("shortcut_drag.bar_hint")
        handle.setAccessibilityLabel(L10n.text("shortcut_drag.move_bar", WorkspaceRow(rawValue: id.rawValue)!.title))
        handle.trackDrag = { [weak workspace, weak handle] event, click in
            guard let workspace, let handle else { return }
            WorkspaceShortcutDrag(workspace: workspace, payload: .bar(id)).track(event, button: handle, click: click)
        }
        verticalTools.orientation = .vertical; verticalTools.alignment = .centerX
        verticalTools.distribution = .fill; verticalTools.spacing = 6
        for view in [handle, horizontalContent, verticalTools] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        verticalTools.isHidden = true
        NSLayoutConstraint.activate([handle.widthAnchor.constraint(equalToConstant: 18), handle.heightAnchor.constraint(equalToConstant: 20)])
        horizontalConstraints = [heightAnchor.constraint(equalToConstant: height),
            handle.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), handle.centerYAnchor.constraint(equalTo: centerYAnchor),
            horizontalContent.leadingAnchor.constraint(equalTo: handle.trailingAnchor, constant: 2), horizontalContent.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            horizontalContent.topAnchor.constraint(equalTo: topAnchor, constant: id == .favorites ? 0 : 2)]
        verticalConstraints = [handle.centerXAnchor.constraint(equalTo: centerXAnchor), handle.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            verticalTools.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), verticalTools.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            verticalTools.topAnchor.constraint(equalTo: handle.bottomAnchor, constant: 4), verticalTools.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            list.widthAnchor.constraint(equalTo: verticalTools.widthAnchor)]
        list.setContentHuggingPriority(.defaultLow, for: .horizontal)
        list.setContentHuggingPriority(.defaultLow, for: .vertical)
        NSLayoutConstraint.activate(horizontalConstraints)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func setVertical(_ value: Bool) {
        guard value != isVertical else { return }
        NSLayoutConstraint.deactivate(value ? horizontalConstraints : verticalConstraints)
        let to = value ? verticalTools : tools
        for view in leading + [list] + trailing {
            (view.superview as? NSStackView)?.removeArrangedSubview(view); view.removeFromSuperview()
        }
        list.isVertical = value
        if !value && barID == .favorites { addSubview(list) }
        else { for view in leading + [list] + trailing { to.addArrangedSubview(view) } }
        overflow?.isHidden = value; verticalTools.isHidden = !value; isVertical = value
        NSLayoutConstraint.activate(value ? verticalConstraints : horizontalConstraints)
        needsLayout = true
    }
}

/// The terminal tree is never rebuilt when a shortcut bar changes its dock.
@MainActor
final class WorkspaceDockHost: NSView {
    let bars: [WorkspaceBarID: WorkspaceShortcutBar]
    private let preferences: WorkspaceViewPreferences
    private let toolbar: NSView
    private let composer: NSView
    private let middle = NSStackView()
    private var docks: [WorkspaceBarEdge: NSStackView] = [:]
    private var sideWidths: [WorkspaceBarEdge: NSLayoutConstraint] = [:]
    private var appliedLayout: WorkspaceBarLayout?
    private var appliedVisible = Set<WorkspaceBarID>()

    init(favorites: WorkspaceShortcutBar, commands: WorkspaceShortcutBar, toolbar: NSView, terminal: NSView,
         composer: NSView, preferences: WorkspaceViewPreferences) {
        bars = [.favorites: favorites, .quickCommands: commands]
        self.toolbar = toolbar; self.composer = composer; self.preferences = preferences
        super.init(frame: .zero)
        for edge in WorkspaceBarEdge.allCases {
            let dock = NSStackView(); dock.orientation = .vertical; dock.alignment = .leading
            dock.distribution = edge.isVertical ? .fillEqually : .fill; dock.spacing = 0
            dock.detachesHiddenViews = true; docks[edge] = dock
            if edge.isVertical { sideWidths[edge] = dock.widthAnchor.constraint(equalToConstant: 180) }
        }
        middle.orientation = .horizontal; middle.alignment = .top; middle.distribution = .fill; middle.spacing = 0
        middle.detachesHiddenViews = true
        for view in [docks[.left]!, terminal, docks[.right]!] {
            middle.addArrangedSubview(view); view.heightAnchor.constraint(equalTo: middle.heightAnchor).isActive = true
        }
        terminal.setContentHuggingPriority(.defaultLow, for: .horizontal)
        terminal.setContentHuggingPriority(.defaultLow, for: .vertical)
        middle.setContentHuggingPriority(.defaultLow, for: .vertical)
        let root = NSStackView(views: [docks[.top]!, toolbar, middle, docks[.bottom]!, composer])
        root.orientation = .vertical; root.alignment = .leading; root.distribution = .fill; root.spacing = 0
        root.detachesHiddenViews = true
        for view in root.arrangedSubviews { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self)
        apply()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func apply() {
        let layout = preferences.barLayout
        let visible = Set(WorkspaceBarID.allCases.filter { preferences.isVisible(WorkspaceRow(rawValue: $0.rawValue)!) })
        guard layout != appliedLayout || visible != appliedVisible else { return }
        // Deactivate cross-parent constraints before moving a bar to another dock.
        NSLayoutConstraint.deactivate(barWidths); barWidths = []
        for dock in docks.values {
            for view in dock.arrangedSubviews { dock.removeArrangedSubview(view); view.removeFromSuperview() }
        }
        for edge in WorkspaceBarEdge.allCases {
            let dock = docks[edge]!, ids = layout[edge].filter { visible.contains($0) }
            dock.isHidden = ids.isEmpty; sideWidths[edge]?.isActive = !ids.isEmpty
            for id in ids {
                let bar = bars[id]!; bar.setVertical(edge.isVertical); bar.isHidden = false
                dock.addArrangedSubview(bar)
                barWidths.append(bar.widthAnchor.constraint(equalTo: dock.widthAnchor))
            }
        }
        for (id, bar) in bars where !visible.contains(id) { bar.isHidden = true }
        NSLayoutConstraint.activate(barWidths)
        appliedLayout = layout; appliedVisible = visible; needsLayout = true
    }
    private var barWidths: [NSLayoutConstraint] = []
    func minimumSize(terminal: NSSize, composerHeight: CGFloat) -> NSSize {
        let layout = preferences.barLayout
        func visible(_ edge: WorkspaceBarEdge) -> [WorkspaceShortcutBar] {
            layout[edge].filter { appliedVisible.contains($0) }.compactMap { bars[$0] }
        }
        let left = visible(.left), right = visible(.right)
        let sides = [left, right]
        let sideHeight = sides.map { CGFloat($0.count) * ($0.map(\.minimumVerticalHeight).max() ?? 0) }.max() ?? 0
        let horizontalHeight = (visible(.top) + visible(.bottom)).reduce(CGFloat(0)) { $0 + $1.horizontalHeight }
        return NSSize(width: terminal.width + (left.isEmpty ? 0 : 180) + (right.isEmpty ? 0 : 180),
            height: max(terminal.height, sideHeight) + horizontalHeight + (toolbar.isHidden ? 0 : 34) + composerHeight)
    }
    struct Destination {
        let edge: WorkspaceBarEdge
        let index: Int
        let frame: NSRect
    }
    func destination(at point: NSPoint, moving bar: WorkspaceBarID) -> Destination? {
        guard bounds.contains(point) else { return nil }
        let layout = preferences.barLayout
        let edge: WorkspaceBarEdge
        if let occupied = WorkspaceBarEdge.allCases.first(where: {
            guard let dock = docks[$0], !dock.isHidden else { return false }
            return convert(dock.bounds, from: dock).contains(point)
        }) { edge = occupied }
        else {
            let distances: [(WorkspaceBarEdge, CGFloat)] = [(.top, bounds.maxY - point.y), (.bottom, point.y - bounds.minY),
                (.left, point.x - bounds.minX), (.right, bounds.maxX - point.x)]
            guard let nearest = distances.min(by: { $0.1 < $1.1 }), nearest.1 <= 48 else { return nil }
            edge = nearest.0
        }
        let ids = layout[edge].filter { $0 != bar }
        let index = ids.firstIndex { id in
            guard let other = bars[id], !other.isHiddenOrHasHiddenAncestor else { return false }
            return point.y > convert(other.bounds, from: other).midY
        } ?? ids.count
        let dock = docks[edge]!
        var rect = !dock.isHidden ? convert(dock.bounds, from: dock) : bounds
        if dock.isHidden {
            switch edge {
            case .top: rect.origin.y = rect.maxY - bars[bar]!.horizontalHeight; rect.size.height = bars[bar]!.horizontalHeight
            case .bottom: rect.origin.y = composer.isHidden ? bounds.minY : convert(composer.bounds, from: composer).maxY; rect.size.height = bars[bar]!.horizontalHeight
            case .left: rect = convert(middle.bounds, from: middle); rect.size.width = min(180, rect.width)
            case .right: rect = convert(middle.bounds, from: middle); rect.origin.x = max(rect.minX, rect.maxX - 180); rect.size.width = min(180, rect.width)
            }
        } else if !ids.isEmpty {
            rect.size.height /= 2
            if index == 0 { rect.origin.y += rect.height }
        }
        return Destination(edge: edge, index: index, frame: rect)
    }
}
