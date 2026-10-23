import AppKit
import SessionCore

@MainActor
final class SFTPTextEditorController: NSWindowController, NSWindowDelegate {
    private let endpoint: SFTPEndpoint
    private let path: SFTPRemotePath
    private let isCurrent: () -> Bool
    private let text = NSTextView()
    private let encoding = NSPopUpButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let pathTitle = label("", small: true)
    private var snapshot: SFTPTextSnapshot?
    private var original = ""
    private var selectedEncoding = String.Encoding.utf8
    private var cancellation: SFTPCancellation?
    private var worker: Task<Void, Never>?
    private var open = true
    private var validityTimer: Timer?
    init(endpoint: SFTPEndpoint, path: SFTPRemotePath, isCurrent: @escaping () -> Bool) {
        self.endpoint = endpoint
        self.path = path
        self.isCurrent = isCurrent
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 850, height: 620), styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        super.init(window: window)
        window.title = endpoint.host + " · " + path.display
        window.isReleasedWhenClosed = false
        window.delegate = self
        encoding.addItems(withTitles: ["UTF-8", "GB18030"])
        encoding.target = self
        encoding.action = #selector(changeEncoding)
        let save = ActionButton(toolText("保存到远端", "Save remote")) { [weak self] in self?.save() }
        let saveAs = ActionButton(toolText("另存到远端…", "Save remote as…")) { [weak self] in self?.save(asNew: true) }
        pathTitle.stringValue = path.display
        let top = NSStackView(views: [pathTitle, NSView(), encoding, save, saveAs])
        top.spacing = 8
        text.isRichText = false
        text.isEditable = false
        text.allowsUndo = true
        text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = text
        let root = NSStackView(views: [top, scroll, status])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        pin(root, to: window.contentView!, inset: 12)
        for child in [top, scroll, status] { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        validityTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.open, !self.isCurrent() else { return }
                self.cancellation?.cancel()
                self.text.isEditable = false
                self.status.stringValue = toolText(
                    "原会话已断开或重连，请重新打开文件。", "Source session ended or reconnected; reopen the file.")
            }
        }
        load()
    }
    required init?(coder: NSCoder) { fatalError("Use init(endpoint:path:isCurrent:)") }
    private func load() {
        let token = SFTPCancellation()
        cancellation = token
        let endpoint = endpoint
        let path = path
        status.stringValue = toolText("读取中（上限 2 MiB）…", "Reading (2 MiB limit)…")
        worker = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<SFTPTextSnapshot, Error> in
                Result {
                    let client = try SFTPClient(endpoint: endpoint, cancellation: token)
                    defer { client.close() }
                    return try client.readSmallFile(path)
                }
            }.value
            guard let self, self.open, self.isCurrent(), !token.isCancelled else { return }
            self.cancellation = nil
            self.worker = nil
            switch result {
            case .success(let snapshot):
                self.snapshot = snapshot
                self.decode()
            case .failure(let error): self.status.stringValue = error.localizedDescription
            }
        }
    }
    private func decode() {
        guard let snapshot else { return }
        guard let value = snapshot.text(encoding: selectedEncoding) else {
            text.string = toolText(
                "当前编码无法无损解码，或这是二进制文件。请选择编码。", "Cannot decode losslessly, or this is a binary file. Choose an encoding.")
            text.isEditable = false
            status.stringValue = toolText("只读 · 未修改远端文件", "Read only · remote file unchanged")
            return
        }
        original = value
        text.string = value
        text.isEditable = true
        text.undoManager?.removeAllActions()
        status.stringValue =
            snapshot.atomicSave
            ? toolText("支持原子保存 · 保存前检查远端变化", "Atomic save available · checks remote changes before saving")
            : toolText("服务端不支持原子替换，仅可另存", "Atomic replacement unavailable; use Save As")
    }
    @objc private func changeEncoding() {
        guard
            text.string == original || !text.isEditable
                || confirm(
                    toolText("重新解码？", "Decode again?"), toolText("将放弃当前未保存编辑", "Unsaved edits will be discarded"),
                    accept: toolText("重新解码", "Decode"))
        else {
            encoding.selectItem(at: selectedEncoding == .utf8 ? 0 : 1)
            return
        }
        selectedEncoding = encoding.indexOfSelectedItem == 0 ? .utf8 : SFTPTextSnapshot.gb18030
        decode()
    }
    private func save(asNew: Bool = false) {
        guard worker == nil, open, isCurrent(), text.isEditable, let snapshot,
            let data = text.string.data(using: selectedEncoding, allowLossyConversion: false)
        else { return }
        var destination: SFTPRemotePath?
        if asNew {
            let field = NSTextField(string: (snapshot.path.lastName?.utf8 ?? "edited.txt") + ".edited")
            field.frame.size = NSSize(width: 500, height: 26)
            let alert = NSAlert()
            alert.messageText = toolText("另存文件名（同一远端目录）", "Save As filename (same remote folder)")
            alert.accessoryView = field
            alert.addButton(withTitle: toolText("另存", "Save As"))
            alert.addButton(withTitle: toolText("取消", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do { destination = try snapshot.path.parent.appending(SFTPName(field.stringValue)) } catch {
                status.stringValue = error.localizedDescription
                return
            }
        } else if !snapshot.atomicSave {
            message(
                toolText("请另存", "Use Save As"),
                toolText("服务端不支持原子替换，原文件未改变。", "The server does not support atomic replacement. Original unchanged."))
            return
        }
        let token = SFTPCancellation()
        cancellation = token
        let endpoint = endpoint
        let target = destination
        text.isEditable = false
        status.stringValue = toolText("保存中…", "Saving…")
        worker = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<SFTPTextSnapshot, Error> in
                Result {
                    let client = try SFTPClient(endpoint: endpoint, cancellation: token)
                    defer { client.close() }
                    return try client.saveSmallFile(snapshot, data: data, saveAs: target)
                }
            }.value
            guard let self, self.open else { return }
            self.worker = nil
            self.cancellation = nil
            guard self.isCurrent(), !token.isCancelled else {
                self.status.stringValue = toolText("原会话已失效，请重新打开文件", "Source session expired; reopen the file")
                return
            }
            self.text.isEditable = true
            switch result {
            case .success(let updated):
                self.snapshot = updated
                self.original = self.text.string
                self.pathTitle.stringValue = updated.path.display
                self.window?.title = self.endpoint.host + " · " + updated.path.display
                self.status.stringValue = toolText("已保存：", "Saved: ") + updated.path.display
            case .failure(let error): self.status.stringValue = error.localizedDescription
            }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        worker == nil && (text.string == original || !text.isEditable)
            || confirm(
                toolText("关闭文件编辑器？", "Close editor?"),
                toolText("未保存编辑将丢弃，进行中的操作将取消。", "Unsaved edits will be discarded and the current operation canceled."),
                accept: toolText("关闭", "Close"))
    }
    func windowWillClose(_ notification: Notification) {
        open = false
        validityTimer?.invalidate()
        validityTimer = nil
        cancellation?.cancel()
        worker?.cancel()
        worker = nil
    }
}

@MainActor
final class SFTPDirectoryTreeController: NSWindowController, NSWindowDelegate, NSOutlineViewDataSource,
    NSOutlineViewDelegate
{
    private final class Node: NSObject {
        let path: SFTPRemotePath
        var children: [Node]?
        init(_ path: SFTPRemotePath) { self.path = path }
    }
    private let endpoint: SFTPEndpoint
    private let root = Node(SFTPRemotePath("/"))
    private let outline = NSOutlineView()
    private let status = label("", small: true)
    private let isCurrent: () -> Bool
    private let navigate: (SFTPRemotePath) -> Void
    private var tokens: [ObjectIdentifier: SFTPCancellation] = [:]
    init(endpoint: SFTPEndpoint, isCurrent: @escaping () -> Bool, navigate: @escaping (SFTPRemotePath) -> Void) {
        self.endpoint = endpoint
        self.isCurrent = isCurrent
        self.navigate = navigate
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 570), styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = toolText("远端目录树 · ", "Remote folders · ") + endpoint.host
        let column = NSTableColumn(identifier: .init("folder"))
        column.title = toolText("目录", "Folder")
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(openSelected)
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        let open = ActionButton(toolText("打开所选目录", "Open selected folder")) { [weak self] in self?.openSelected() }
        let stack = NSStackView(views: [scroll, status, open])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        pin(stack, to: window.contentView!, inset: 12)
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        outline.reloadData()
        outline.expandItem(root)
        load(root)
    }
    required init?(coder: NSCoder) { fatalError("Use init(endpoint:isCurrent:navigate:)") }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        item == nil ? 1 : (item as? Node)?.children?.count ?? 0
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        item == nil ? root : (item as! Node).children![index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { true }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        return label(node.path.lastName?.display ?? "/", small: true)
    }
    func outlineViewItemWillExpand(_ notification: Notification) {
        if let node = notification.userInfo?["NSObject"] as? Node { load(node) }
    }
    private func load(_ node: Node) {
        guard isCurrent(), node.children == nil, tokens[ObjectIdentifier(node)] == nil else { return }
        let token = SFTPCancellation()
        tokens[ObjectIdentifier(node)] = token
        let endpoint = endpoint
        let path = node.path
        Task { [weak self, weak node] in
            let result = await Task.detached { () -> Result<SFTPDirectoryListing, Error> in
                Result {
                    let client = try SFTPClient(endpoint: endpoint, cancellation: token)
                    defer { client.close() }
                    return try client.listDirectory(path)
                }
            }.value
            guard let self, let node, self.isCurrent(), !token.isCancelled else { return }
            self.tokens[ObjectIdentifier(node)] = nil
            switch result {
            case .success(let listing):
                node.children = listing.entries.filter {
                    $0.attributes.kind == .directory && $0.name != "." && $0.name != ".."
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.compactMap {
                    try? Node(listing.path.appending($0.rawName))
                }
                self.outline.reloadItem(node, reloadChildren: true)
                self.outline.expandItem(node)
            case .failure(let error): self.status.stringValue = error.localizedDescription
            }
        }
    }
    @objc private func openSelected() {
        guard isCurrent(), let node = outline.item(atRow: outline.selectedRow) as? Node else { return }
        navigate(node.path)
    }
    func windowWillClose(_ notification: Notification) {
        for token in tokens.values { token.cancel() }
        tokens.removeAll()
    }
}
