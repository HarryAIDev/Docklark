import AppKit
import SessionCore

private struct SFTPDragEntry: Codable {
    let window: UUID
    let directory: String
    let name: String
}

@MainActor
final class SFTPFilePane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private static let remoteDrag = NSPasteboard.PasteboardType("com.docklark.sftp.remote-file")
    let remote: Bool
    let dragIdentity: UUID
    let table = NSTableView()
    let pathField = NSTextField()
    private let icons = SFTPFileIconProvider()
    private let status = NSTextField(labelWithString: "")
    private var entries: [SFTPEntry] = []
    private var visible: [SFTPEntry] = []
    private var navigationButtons: [NSButton] = []
    private var mutationButtons: [NSButton] = []
    private(set) var directory: String
    var showsHidden = false { didSet { filter() } }
    var available = true { didSet { updateControls() } }
    var busy = false { didSet { updateControls() } }
    var mayMutate = true { didSet { updateControls() } }
    var onNavigate: ((String) -> Void)?
    var onTransfer: (([SFTPEntry]) -> Void)?
    var onUpload: (([URL]) -> Void)?
    var onDownload: (([String]) -> Void)?
    var onCreateDirectory: (() -> Void)?
    var onRename: ((SFTPEntry) -> Void)?
    var onDelete: (([SFTPEntry]) -> Void)?

    init(remote: Bool, path: String, dragIdentity: UUID) {
        self.remote = remote; directory = path; self.dragIdentity = dragIdentity
        super.init(frame: .zero)
        let title = label(remote ? "远端 · SFTP" : "本地 · Mac")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        pathField.stringValue = path; pathField.placeholderString = remote ? "远端绝对路径" : "本地目录"
        pathField.target = self; pathField.action = #selector(go)
        pathField.setAccessibilityLabel(remote ? "远端目录路径" : "本地目录路径")
        let up = ActionButton("上级") { [weak self] in
            guard let self else { return }; self.navigate(SFTPPath.parent(self.directory))
        }
        let home = ActionButton("主目录") { [weak self] in
            guard let self else { return }; self.navigate(self.remote ? "." : NSHomeDirectory())
        }
        let refresh = ActionButton("刷新") { [weak self] in
            guard let self else { return }; self.navigate(self.directory)
        }
        navigationButtons = [up, home, refresh]
        let navigation = NSStackView(views: [up, home, pathField, refresh]); navigation.spacing = 4
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.borderType = .bezelBorder; scroll.documentView = table
        table.delegate = self; table.dataSource = self; table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true; table.rowHeight = 25; table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (id, name, width) in [("name", "名称", 230.0), ("size", "大小", 80.0), ("kind", "类型", 70.0), ("date", "修改时间", 140.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = name; column.width = width
            column.minWidth = id == "name" ? 130 : 60; table.addTableColumn(column)
        }
        table.target = self; table.doubleAction = #selector(openSelection)
        table.setAccessibilityLabel(remote ? "远端文件列表" : "本地文件列表")
        table.registerForDraggedTypes(remote ? [.fileURL] : [Self.remoteDrag])
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(remote ? [] : .copy, forLocal: false)
        let transfer = ActionButton(remote ? "下载所选 ←" : "上传所选 →") { [weak self] in
            guard let self, self.available, !self.busy else { return }; self.onTransfer?(self.selectedEntries)
        }
        let create = ActionButton("新建文件夹") { [weak self] in self?.onCreateDirectory?() }
        let rename = ActionButton("重命名") { [weak self] in
            guard let self, self.selectedEntries.count == 1, let item = self.selectedEntries.first else { return }
            self.onRename?(item)
        }
        let delete = ActionButton("删除…") { [weak self] in
            guard let self, !self.selectedEntries.isEmpty else { return }; self.onDelete?(self.selectedEntries)
        }
        mutationButtons = [create, rename, delete]
        navigationButtons.append(transfer)
        let actions = NSStackView(views: [transfer, create, rename, delete]); actions.spacing = 4
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        let root = NSStackView(views: [title, navigation, scroll, actions, status])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 7
        pin(root, to: self, inset: 8)
        for child in [navigation, scroll, actions, status] { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        updateControls()
    }
    required init?(coder: NSCoder) { fatalError("Use init(remote:path:dragIdentity:)") }
    var selectedEntries: [SFTPEntry] { table.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil } }
    func show(path: String, entries: [SFTPEntry]) {
        icons.reset()
        directory = path; pathField.stringValue = path; self.entries = entries; filter(); busy = false
    }
    func showError(_ text: String) {
        // Never display an unverified destination beside the previous directory's entries.
        busy = false; pathField.stringValue = directory
        status.stringValue = text; status.toolTip = text
    }
    private func filter() {
        visible = entries.filter { showsHidden || !$0.name.hasPrefix(".") }.sorted {
            if ($0.attributes.kind == .directory) != ($1.attributes.kind == .directory) { return $0.attributes.kind == .directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        table.deselectAll(nil); table.reloadData()
        status.stringValue = "\(visible.count) 项" + (showsHidden ? " · 包含隐藏文件" : "")
    }
    private func updateControls() {
        pathField.isEnabled = available && !busy
        navigationButtons.forEach { $0.isEnabled = available && !busy }
        mutationButtons.forEach { $0.isEnabled = available && !busy && mayMutate }
        if busy { status.stringValue = "正在读取目录…" }
    }
    private func navigate(_ path: String) { guard available, !busy else { return }; onNavigate?(path) }
    @objc private func go() { navigate(pathField.stringValue) }
    @objc private func openSelection() {
        guard available, !busy, table.clickedRow >= 0, visible.indices.contains(table.clickedRow) else { return }
        let entry = visible[table.clickedRow]
        if entry.attributes.kind == .directory, let path = try? SFTPPath.join(directory, entry.name) { navigate(path) }
        else if entry.attributes.kind == .file { onTransfer?([entry]) }
        else { message("不支持此文件类型", "不跟随符号链接，不打开设备文件。") }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visible.indices.contains(row) else { return nil }
        let item = visible[row]
        if tableColumn?.identifier.rawValue == "name" {
            let cell = (tableView.makeView(withIdentifier: SFTPFileNameCell.reuseIdentifier, owner: nil) as? SFTPFileNameCell)
                ?? SFTPFileNameCell(frame: .zero)
            let descriptor = SFTPFileIconDescriptor(entry: item,
                localDirectory: remote ? nil : URL(fileURLWithPath: directory, isDirectory: true))
            cell.configure(name: item.name, image: icons.image(for: descriptor))
            return cell
        }
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 12); field.lineBreakMode = .byTruncatingMiddle
        switch tableColumn?.identifier.rawValue {
        case "size": field.stringValue = item.attributes.kind == .directory ? "—" : item.attributes.size.map(Self.bytes) ?? "—"
        case "kind": field.stringValue = Self.kind(item.attributes.kind)
        case "date":
            if let seconds = item.attributes.modified {
                field.stringValue = DateFormatter.localizedString(from: Date(timeIntervalSince1970: Double(seconds)), dateStyle: .short, timeStyle: .short)
            } else { field.stringValue = "—" }
        default: break
        }
        field.toolTip = SFTPPath.display(item.name); return field
    }
    static func bytes(_ count: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file) }
    private static func kind(_ kind: SFTPFileKind) -> String {
        switch kind { case .file: "文件"; case .directory: "文件夹"; case .symbolicLink: "符号链接"; case .other: "其他" }
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard available, !busy, visible.indices.contains(row) else { return nil }
        let entry = visible[row], item = NSPasteboardItem()
        guard entry.attributes.kind == .file || entry.attributes.kind == .directory else { return nil }
        if remote {
            let payload = SFTPDragEntry(window: dragIdentity, directory: directory, name: entry.name)
            guard let data = try? JSONEncoder().encode(payload) else { return nil }; item.setData(data, forType: Self.remoteDrag)
        } else {
            item.setString(URL(fileURLWithPath: directory).appendingPathComponent(entry.name).absoluteString, forType: .fileURL)
        }
        return item
    }
    private func localURLs(_ info: any NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    private func remotePaths(_ info: any NSDraggingInfo) -> [String] {
        (info.draggingPasteboard.pasteboardItems ?? []).compactMap {
            guard let data = $0.data(forType: Self.remoteDrag), data.count <= 32_768,
                  let payload = try? JSONDecoder().decode(SFTPDragEntry.self, from: data), payload.window == dragIdentity else { return nil }
            return try? SFTPPath.join(payload.directory, payload.name)
        }
    }
    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard available, !busy else { return [] }
        tableView.setDropRow(-1, dropOperation: .above) // Always the displayed directory, never a guessed hovered row.
        return (remote ? !localURLs(info).isEmpty : !remotePaths(info).isEmpty) ? .copy : []
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard available, !busy else { return false }
        if remote { let urls = localURLs(info); guard !urls.isEmpty else { return false }; onUpload?(urls) }
        else { let paths = remotePaths(info); guard !paths.isEmpty else { return false }; onDownload?(paths) }
        return true
    }
}
