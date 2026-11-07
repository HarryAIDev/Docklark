import AppKit
import SessionCore

/// A full-height table in the answer. Only horizontal scrolling belongs to the
/// table; vertical wheel events always reach the containing conversation.
@MainActor
final class AIResultTableView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private var result: AIMarkdownTable
    private let table = AIAnswerTable()
    private let scroll = AIAnswerScrollView()
    private var height: NSLayoutConstraint!
    private var fittedWidth: CGFloat = -1
    private var fittedScrollerStyle: NSScroller.Style?
    private var pendingHeight: CGFloat?
    private var fitting = false
    private var rowHeights: [CGFloat] = []
    private var rendered: [[NSAttributedString]]
    private var exportButtons: [NSButton] = []
    private var measuredWidths: [CGFloat] = []
    private var changedRows = IndexSet()
    private var preferredWidths: [CGFloat] = []
    private var measuredRowCount = -1
    private var streaming: Bool
    override var isFlipped: Bool { true }
    init(_ result: AIMarkdownTable, allowsExport: Bool = true, allowsExpansion: Bool = true) {
        self.result = result
        streaming = !allowsExport
        rendered = result.rows.map { row in row.map { value in
            let text = AIMarkdownRenderer.render(value)
            return text.length > 0 ? text.attributedSubstring(from: NSRange(location: 0, length: text.length - 1)) : text
        } }
        super.init(frame: .zero)
        table.dataSource = self; table.delegate = self; table.style = .plain
        table.columnAutoresizingStyle = .noColumnAutoresizing; table.intercellSpacing = .zero
        table.gridStyleMask = [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
        table.gridColor = .separatorColor; table.backgroundColor = .controlBackgroundColor
        table.selectionHighlightStyle = .none; table.allowsColumnReordering = false
        table.identifier = .init("Docklark.AI.ResultTable"); table.setAccessibilityLabel("AI 查询结果表格")
        for (i, title) in result.headers.enumerated() {
            let column = NSTableColumn(identifier: .init(String(i))); column.title = title
            column.width = 130; column.minWidth = 80; column.resizingMask = []
            table.addTableColumn(column)
        }
        table.headerView?.frame.size.height = 30
        scroll.documentView = table; scroll.hasVerticalScroller = false
        scroll.horizontalScroller = AIThinScroller(frame: NSRect(x: 0, y: 0, width: 100, height: 14)); scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true; scroll.drawsBackground = false; scroll.borderType = .noBorder
        height = scroll.heightAnchor.constraint(equalToConstant: CGFloat(result.rows.count) * 32 + 32); height.isActive = true
        let copy = ActionButton("复制表格") { [weak self] in self?.copyMenu() }
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copy.identifier = .init("Docklark.AI.Table.Copy")
        copy.toolTip = "复制表格：Markdown、CSV 或电子表格"; copy.setAccessibilityLabel("复制表格")
        let export = ActionButton("导出…") { [weak self] in self?.exportMenu() }
        export.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
        export.identifier = .init("Docklark.AI.Table.Export")
        export.toolTip = "导出表格：CSV 或 Markdown"; export.setAccessibilityLabel("导出表格")
        let tools = NSStackView(views: [NSView(), copy, export]); tools.spacing = 5
        if allowsExpansion {
            let expand = ActionButton("放大查看") { [weak self] in if let self { AIResultTableWindows.shared.open(self.result) } }
            expand.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)
            expand.imagePosition = .imageOnly; expand.toolTip = "放大查看完整表格"; expand.setAccessibilityLabel("放大查看表格")
            expand.identifier = .init("Docklark.AI.Table.Expand"); tools.addArrangedSubview(expand)
        }
        exportButtons = tools.arrangedSubviews.compactMap { $0 as? NSButton }
        for control in exportButtons { control.controlSize = .small; control.isBordered = false; control.isEnabled = allowsExport }
        let card = NSBox(); card.boxType = .custom; card.titlePosition = .noTitle; card.cornerRadius = 9
        card.borderColor = .separatorColor; card.borderWidth = 1; card.fillColor = .controlBackgroundColor
        card.contentViewMargins = .zero; pin(scroll, to: card.contentView!, inset: 1)
        let root = NSStackView(views: [tools, card]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 5
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: self)
        scroll.onLayout = { [weak self] in self?.fitColumns() }
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func update(_ next: AIMarkdownTable, allowsExport: Bool) {
        for button in exportButtons where button.isEnabled != allowsExport { button.isEnabled = allowsExport }
        let finishedStreaming = streaming && allowsExport
        streaming = !allowsExport
        guard next != result else {
            if finishedStreaming { preferredWidths = []; fittedWidth = -1; fitColumns() }
            return
        }
        let old = result, oldRendered = rendered
        changedRows = IndexSet(next.rows.indices.filter { !old.rows.indices.contains($0) || old.rows[$0] != next.rows[$0] })
        rendered = next.rows.enumerated().map { index, row in
            if old.rows.indices.contains(index), old.rows[index] == row { return oldRendered[index] }
            return row.map { value in
                let text = AIMarkdownRenderer.render(value)
                return text.length > 0 ? text.attributedSubstring(from: NSRange(location: 0, length: text.length - 1)) : text
            }
        }
        result = next
        if old.headers != next.headers {
            for column in table.tableColumns { table.removeTableColumn(column) }
            for (index, name) in next.headers.enumerated() {
                let column = NSTableColumn(identifier: .init(String(index))); column.title = name
                column.minWidth = 80; column.resizingMask = []; table.addTableColumn(column)
            }
            measuredWidths = []; preferredWidths = []; measuredRowCount = -1
        }
        if !streaming || next.rows.count != measuredRowCount { preferredWidths = [] }
        fittedWidth = -1; fitColumns()
    }
    override func layout() { super.layout(); fitColumns() }
    private func fitColumns() {
        let width = scroll.contentSize.width
        guard !fitting, width > 0,
              abs(width - fittedWidth) > 0.1 || fittedScrollerStyle != scroll.scrollerStyle else { return }
        fitting = true; defer { fitting = false }
        fittedWidth = width; fittedScrollerStyle = scroll.scrollerStyle
        if preferredWidths.isEmpty {
            preferredWidths = naturalColumnWidths()
            measuredRowCount = result.rows.count
        }
        let widths = AIAnswerTableColumnLayout.widths(available: width, preferred: preferredWidths)
        let documentWidth = widths.reduce(0, +)
        for (index, column) in table.tableColumns.enumerated() {
            column.width = widths[index]
        }
        let needsHorizontal = documentWidth > width
        scroll.hasHorizontalScroller = needsHorizontal
        let oldHeights = rowHeights
        let widthsChanged = widths != measuredWidths
        measuredWidths = widths
        rowHeights = rendered.enumerated().map { index, cells in
            if !widthsChanged, !changedRows.contains(index), oldHeights.indices.contains(index) { return oldHeights[index] }
            return max(32, cells.enumerated().map { index, text in
                let cellWidth = widths.indices.contains(index) ? widths[index] : 80
                return ceil(text.boundingRect(with: NSSize(width: max(1, cellWidth - 16), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 14
            }.max() ?? 32)
        }
        changedRows = []
        table.reloadData()
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<result.rows.count))
        let rowsHeight = rowHeights.reduce(0, +)
        table.setFrameSize(NSSize(width: documentWidth, height: rowsHeight))
        // Reserve a separate lane even for overlay scrollers. They must never
        // cover the last row, and legacy scrollers reduce the clip height.
        let horizontal = needsHorizontal ? NSScroller.scrollerWidth(for: scroll.horizontalScroller?.controlSize ?? .regular, scrollerStyle: .legacy) : 0
        let nextHeight = ceil(rowsHeight + (table.headerView?.frame.height ?? 0) + horizontal + 1)
        let scheduled = pendingHeight != nil
        pendingHeight = nextHeight
        // Updating constraints inside NSScrollView.tile/layout can leave its
        // clip frame one resize behind. Commit the final height next cycle.
        if !scheduled {
            DispatchQueue.main.async { [weak self] in
                guard let self, let next = pendingHeight else { return }
                pendingHeight = nil; height.constant = next
            }
        }
    }
    private func naturalColumnWidths() -> [CGFloat] {
        var widths = result.headers.map {
            ceil(($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width) + 24
        }
        // A partial row grows on every token. Refit only as a row completes or
        // the response finishes, so typing cannot continuously shift columns.
        let count = streaming && rendered.count > 1 ? rendered.count - 1 : rendered.count
        // Bound measurement work independently of the number of table rows.
        let stride = max(1, Int(ceil(Double(count) / 256)))
        for row in Swift.stride(from: 0, to: count, by: stride) {
            for (column, text) in rendered[row].enumerated() where widths.indices.contains(column) {
                let natural = text.length > 1024 ? 720 : ceil(text.size().width) + 16
                widths[column] = max(widths[column], min(720, natural))
            }
        }
        return widths
    }
    private func copyMenu() {
        let menu = NSMenu()
        for (name, value) in [("复制 Markdown", result.markdown), ("复制 CSV", result.csv), ("复制到电子表格", result.tsv)] {
            menu.addItem(ActionMenuItem(name) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) })
        }
        menu.popUp(positioning: nil, at: NSPoint(x: max(0, bounds.width - 220), y: 26), in: self)
    }
    private func exportMenu() {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("CSV (.csv)…") { [weak self] in AIMessageRow.export(self?.result.csv ?? "", name: "Docklark-AI.csv", window: self?.window) })
        menu.addItem(ActionMenuItem("Markdown (.md)…") { [weak self] in AIMessageRow.export(self?.result.markdown ?? "", name: "Docklark-AI.md", window: self?.window) })
        menu.popUp(positioning: nil, at: NSPoint(x: max(0, bounds.width - 160), y: 26), in: self)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { result.rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { rowHeights.indices.contains(row) ? rowHeights[row] : 32 }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard rendered.indices.contains(row), let i = column.flatMap({ Int($0.identifier.rawValue) }), rendered[row].indices.contains(i) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("Docklark.AI.TableCell.\(i)")
        let cell: NSTableCellView
        if let reusable = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView { cell = reusable }
        else {
            cell = NSTableCellView(); cell.identifier = identifier
            let field = AIResponseTextField(wrappingLabelWithString: ""); field.isSelectable = true
            field.maximumNumberOfLines = 0; field.lineBreakMode = .byWordWrapping
            cell.textField = field; pin(field, to: cell, inset: 7)
        }
        guard let field = cell.textField else { return cell }
        field.attributedStringValue = rendered[row][i]
        field.toolTip = result.rows[row][i]
        return cell
    }
}

/// Content-based allocation with whole-point rounding and no phantom overflow.
enum AIAnswerTableColumnLayout {
    static func widths(available: CGFloat, preferred: [CGFloat]) -> [CGFloat] {
        guard !preferred.isEmpty else { return [] }
        let minimum: CGFloat = 80
        let total = max(floor(available), minimum * CGFloat(preferred.count))
        let natural = preferred.map { min(720, max(minimum, $0.isFinite ? $0 : minimum)) }
        let sum = natural.reduce(0, +)
        let shares: [CGFloat]
        if sum <= total {
            shares = natural.map { $0 * total / sum }
        } else {
            let remaining = total - minimum * CGFloat(preferred.count)
            let demand = sum - minimum * CGFloat(preferred.count)
            shares = natural.map { minimum + ($0 - minimum) * remaining / demand }
        }
        var rounded = shares.map { floor($0) }
        var remainder = Int(total - rounded.reduce(0, +))
        for index in shares.indices.sorted(by: { shares[$0] - rounded[$0] > shares[$1] - rounded[$1] }) where remainder > 0 {
            rounded[index] += 1; remainder -= 1
        }
        return rounded
    }
}

@MainActor
private final class AIAnswerTable: NSTableView {
    override func scrollWheel(with event: NSEvent) { enclosingScrollView?.scrollWheel(with: event) }
}

@MainActor
private final class AIAnswerScrollView: NSScrollView {
    var onLayout: (() -> Void)?
    override func layout() { super.layout(); onLayout?() }
    override func tile() { super.tile(); onLayout?() }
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

@MainActor
private final class AIResultTableWindows: NSObject, NSWindowDelegate {
    static let shared = AIResultTableWindows()
    private var windows: [NSWindow] = []
    func open(_ result: AIMarkdownTable) {
        let area = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 900)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(1400, area.width * 0.94), height: min(900, area.height * 0.9)), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "AI 查询结果 · 表格"; window.minSize = NSSize(width: 520, height: 360)
        window.isReleasedWhenClosed = false; window.delegate = self; window.collectionBehavior = [.fullScreenPrimary]
        let outer = NSScrollView(); outer.hasVerticalScroller = true; outer.drawsBackground = false
        let document = ToolDocumentStack(); document.orientation = .vertical; document.alignment = .leading; document.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        let table = AIResultTableView(result, allowsExpansion: false); document.addArrangedSubview(table)
        table.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -28).isActive = true
        outer.documentView = document; document.translatesAutoresizingMaskIntoConstraints = false
        document.widthAnchor.constraint(equalTo: outer.contentView.widthAnchor).isActive = true
        pin(outer, to: window.contentView!); windows.append(window); window.center(); window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { if let window = notification.object as? NSWindow { windows.removeAll { $0 === window } } }
}
