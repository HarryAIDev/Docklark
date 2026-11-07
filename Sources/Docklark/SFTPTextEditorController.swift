import AppKit
import SessionCore

@MainActor
final class SFTPTextEditorController: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    private static let editors = NSHashTable<SFTPTextEditorController>.weakObjects()
    private static var retainedEditors: [UUID: SFTPTextEditorController] = [:]
    static var presentedEditors: [SFTPTextEditorController] { Array(retainedEditors.values) }
    private let editorID = UUID()
    static func confirmApplicationTermination(approve: ((String) -> Bool)? = nil) -> Bool {
        let pending = editors.allObjects.filter { $0.open && ($0.hasUnsavedChanges || $0.isBusy) }
        guard !pending.isEmpty else { return true }
        let detail = pending.map { $0.window?.title ?? $0.initialPath.display }.joined(separator: "\n")
        return approve?(detail) ?? confirm(toolText("放弃未保存编辑并退出？", "Discard unsaved edits and quit?"), detail + "\n\n" + toolText("未保存的编辑会丢失，进行中的读写会取消。", "Unsaved edits will be lost and active reads or writes canceled."), accept: toolText("放弃并退出", "Discard and quit"))
    }
    private let endpoint: SFTPEndpoint
    private let initialPath: SFTPRemotePath
    private let isCurrent: () -> Bool
    let text = NSTextView()
    let encoding = NSPopUpButton()
    let status = NSTextField(wrappingLabelWithString: "")
    private let position = NSTextField(labelWithString: "")
    private let dirty = NSTextField(labelWithString: "")
    private let pathTitle = label("", small: true)
    private var saveButton: NSButton?
    private var saveAsButton: NSButton?
    private(set) var snapshot: SFTPTextSnapshot?
    private var original = ""
    private static let encodings: [SFTPTextDocument.Encoding] = [.utf8, .gb18030, .utf16LE, .utf16BE]
    private var selectedEncoding = SFTPTextDocument.Encoding.utf8
    private var representation: SFTPTextDocument?
    private var autoDetectEncoding = true
    private let format = NSTextField(labelWithString: "")
    private let lineEndings = NSPopUpButton()
    private var cancellation: SFTPCancellation?
    private var worker: Task<Void, Never>?
    private var open = true
    private var hasDecoded = false
    private var validityTimer: Timer?
    private(set) var ruler: TextLineNumberRuler!
    var approveSave: ((TextDifference, String) -> Bool)?
    var approveDiscard: (() -> Bool)?
    var requestSaveAsName: ((String) -> String?)?
    var isBusy: Bool { worker != nil }
    var isOpen: Bool { open }
    func presentRetained() {
        Self.retainedEditors[editorID] = self
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
    }
    var hasUnsavedChanges: Bool { hasDecoded && text.string != original }

    init(endpoint: SFTPEndpoint, path: SFTPRemotePath, initialSnapshot: SFTPTextSnapshot? = nil, isCurrent: @escaping () -> Bool) {
        self.endpoint = endpoint; initialPath = path; self.isCurrent = isCurrent
        let window = RemoteTextEditorWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = endpoint.label + " · " + path.display; window.isReleasedWhenClosed = false; window.delegate = self
        window.minSize = NSSize(width: 720, height: 420)
        window.onSave = { [weak self] in self?.save(asNew: $0) }
        window.onFind = { [weak self] in self?.showFind(replace: $0) }
        window.onGoToLine = { [weak self] in self?.askLine() }
        encoding.addItems(withTitles: Self.encodings.map(\.rawValue)); encoding.target = self; encoding.action = #selector(changeEncoding)
        encoding.setAccessibilityLabel(toolText("文件编码", "File encoding"))
        let save = ActionButton(toolText("保存到远端", "Save remote")) { [weak self] in self?.save() }
        let saveAs = ActionButton(toolText("另存到远端…", "Save remote as…")) { [weak self] in self?.save(asNew: true) }
        save.identifier = .init("Docklark.Editor.Save"); saveAs.identifier = .init("Docklark.Editor.SaveAs")
        save.toolTip = toolText("先检查差异，再保存 · ⌘S", "Review changes, then save · ⌘S")
        saveButton = save; saveAsButton = saveAs
        pathTitle.stringValue = path.display; pathTitle.lineBreakMode = .byTruncatingMiddle
        pathTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); pathTitle.toolTip = path.display
        let top = NSStackView(views: [pathTitle, NSView(), encoding, save, saveAs]); top.spacing = 8
        let find = ActionButton(toolText("查找", "Find")) { [weak self] in self?.showFind(replace: false) }
        let replace = ActionButton(toolText("替换", "Replace")) { [weak self] in self?.showFind(replace: true) }
        let go = ActionButton(toolText("跳转行…", "Go to line…")) { [weak self] in self?.askLine() }
        find.identifier = .init("Docklark.Editor.Find"); replace.identifier = .init("Docklark.Editor.Replace"); go.identifier = .init("Docklark.Editor.GoToLine")
        find.toolTip = "⌘F"; replace.toolTip = "⌥⌘F"; go.toolTip = "⌘L"
        dirty.identifier = .init("Docklark.Editor.Dirty"); position.identifier = .init("Docklark.Editor.Position")
        dirty.font = .systemFont(ofSize: 12); position.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        lineEndings.addItems(withTitles: [toolText("保持换行", "Keep line endings"), "LF", "CRLF"])
        lineEndings.target = self; lineEndings.action = #selector(convertLineEndings)
        lineEndings.setAccessibilityLabel(toolText("换行格式", "Line endings"))
        format.font = .systemFont(ofSize: 11); format.textColor = .secondaryLabelColor
        let tools = NSStackView(views: [find, replace, go, lineEndings, NSView(), format, dirty, position]); tools.spacing = 8
        text.isRichText = false; text.isEditable = false; text.allowsUndo = true
        text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false; text.isAutomaticTextReplacementEnabled = false
        text.isVerticallyResizable = true; text.autoresizingMask = [.width]
        text.minSize = .zero; text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true; text.textContainer?.containerSize.height = CGFloat.greatestFiniteMagnitude
        text.textContainerInset = NSSize(width: 6, height: 6); text.delegate = self
        text.usesFindBar = true; text.isIncrementalSearchingEnabled = true
        text.setAccessibilityLabel(toolText("远端文件内容", "Remote file contents")); text.identifier = .init("Docklark.Editor.Text")
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = text; scroll.findBarPosition = .aboveContent
        ruler = TextLineNumberRuler(scroll: scroll, text: text); scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true; scroll.rulersVisible = true
        ruler.onIndexChanged = { [weak self] in self?.updatePosition() }
        let root = NSStackView(views: [top, tools, scroll, status]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        pin(root, to: window.contentView!, inset: 12)
        for child in [top, tools, scroll, status] { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        status.font = .systemFont(ofSize: 11); status.maximumNumberOfLines = 3; status.isSelectable = true
        validityTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkValidity() }
        }
        if let initialSnapshot { snapshot = initialSnapshot; decode() } else { load() }
        Self.editors.add(self)
    }
    required init?(coder: NSCoder) { fatalError("Use init(endpoint:path:isCurrent:)") }
    private func load() {
        let token = SFTPCancellation(); cancellation = token
        let endpoint = endpoint, path = initialPath
        status.stringValue = toolText("读取中（上限 2 MiB）…", "Reading (2 MiB limit)…")
        worker = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<SFTPTextSnapshot, Error> in
                Result { let client = try SFTPClient(endpoint: endpoint, cancellation: token); defer { client.close() }; return try client.readSmallFile(path) }
            }.value
            guard let self, self.open else { return }
            self.worker = nil; self.cancellation = nil
            guard self.isCurrent(), !token.isCancelled else { self.checkValidity(); return }
            switch result {
            case .success(let snapshot): self.snapshot = snapshot; self.decode()
            case .failure(let error): self.status.stringValue = error.localizedDescription; self.updateDocumentState()
            }
        }
        updateDocumentState()
    }
    private func decode() {
        guard let snapshot else { return }
        guard snapshot.data.count <= SFTPTextSnapshot.maximumBytes, let document = SFTPTextDocument.decode(snapshot.data, as: autoDetectEncoding ? nil : selectedEncoding) else {
            hasDecoded = false; text.string = toolText("当前编码无法无损解码，或这是二进制文件。请选择编码。", "Cannot decode losslessly, or this is a binary file. Choose an encoding.")
            status.stringValue = toolText("只读 · 未修改远端文件", "Read only · remote file unchanged")
            updateDocumentState(); ruler.updateIndex(); return
        }
        representation = document; selectedEncoding = document.encoding
        encoding.selectItem(at: Self.encodings.firstIndex(of: selectedEncoding) ?? 0)
        autoDetectEncoding = false
        format.stringValue = document.encoding.rawValue + (document.byteOrderMark.isEmpty ? "" : " BOM") + " · " + document.lineEnding
        hasDecoded = true; original = document.text; text.string = document.text; text.undoManager?.removeAllActions()
        status.stringValue = snapshot.atomicSave
            ? toolText("保存前预览差异并检查远端变化", "Reviews the diff and checks remote changes before saving")
            : toolText("服务端不支持原子替换，仅可另存", "Atomic replacement unavailable; use Save As")
        ruler.updateIndex(); updateDocumentState()
    }
    func textDidChange(_ notification: Notification) {
        format.stringValue = selectedEncoding.rawValue + (representation?.byteOrderMark.isEmpty == false ? " BOM" : "") + " · " + SFTPTextDocument.lineEnding(in: text.string)
        ruler.updateIndex(); updateDocumentState()
    }
    func textViewDidChangeSelection(_ notification: Notification) { updatePosition() }
    private func updatePosition() {
        position.stringValue = ruler.isIndexing ? toolText("更新行号…", "Updating lines…")
            : toolText("第 \(ruler.index.line(at: text.selectedRange().location)) / \(ruler.index.starts.count) 行", "Line \(ruler.index.line(at: text.selectedRange().location)) / \(ruler.index.starts.count)")
    }
    private func updateDocumentState() {
        window?.isDocumentEdited = hasUnsavedChanges
        dirty.stringValue = hasUnsavedChanges ? toolText("未保存", "Unsaved") : ""
        text.isEditable = hasDecoded && isCurrent() && worker == nil && open
        encoding.isEnabled = worker == nil && open && isCurrent()
        lineEndings.isEnabled = text.isEditable
        saveButton?.isEnabled = text.isEditable && hasUnsavedChanges && snapshot?.atomicSave == true
        saveAsButton?.isEnabled = text.isEditable
        updatePosition()
    }
    func checkValidity() {
        guard open else { return }
        if !isCurrent() {
            cancellation?.cancel(); text.isEditable = false
            status.stringValue = toolText("原会话已断开或重连；编辑内容仍保留，请复制需要的内容后重新打开文件。", "Source session ended or reconnected. Edits are retained; copy needed text and reopen the file.")
            updateDocumentState()
        }
    }
    @objc func changeEncoding() {
        guard worker == nil, isCurrent() else { return }
        if hasUnsavedChanges && !(approveDiscard?() ?? confirm(toolText("重新解码？", "Decode again?"), toolText("将放弃当前未保存编辑", "Unsaved edits will be discarded"), accept: toolText("重新解码", "Decode"))) {
            encoding.selectItem(at: Self.encodings.firstIndex(of: selectedEncoding) ?? 0); return
        }
        selectedEncoding = Self.encodings[max(0, encoding.indexOfSelectedItem)]; autoDetectEncoding = false; decode()
    }
    @objc private func convertLineEndings() {
        guard text.isEditable, lineEndings.indexOfSelectedItem > 0 else { return }
        let normalized = text.string.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let updated = lineEndings.indexOfSelectedItem == 2 ? normalized.replacingOccurrences(of: "\n", with: "\r\n") : normalized
        let range = NSRange(location: 0, length: (text.string as NSString).length)
        if text.shouldChangeText(in: range, replacementString: updated) { text.textStorage?.replaceCharacters(in: range, with: updated); text.didChangeText() }
        lineEndings.selectItem(at: 0)
    }
    func showFind(replace: Bool) {
        window?.makeFirstResponder(text)
        let item = NSMenuItem(); item.tag = (replace ? NSTextFinder.Action.showReplaceInterface : .showFindInterface).rawValue
        text.performFindPanelAction(item)
    }
    @discardableResult
    func goToLine(_ line: Int) -> Bool {
        guard !ruler.isIndexing, let range = ruler.index.range(of: line), !text.hasMarkedText() else {
            status.stringValue = toolText("请输入有效行号，或等待行号更新完成。", "Enter a valid line number, or wait for the line index."); return false
        }
        text.setSelectedRange(NSRange(location: range.location, length: 0)); text.scrollRangeToVisible(range)
        window?.makeFirstResponder(text); updatePosition(); return true
    }
    private func askLine() {
        let field = NSTextField(string: String(ruler.index.line(at: text.selectedRange().location))); field.frame.size = NSSize(width: 200, height: 26)
        let alert = NSAlert(); alert.messageText = toolText("跳转到行", "Go to line"); alert.informativeText = "1…" + String(ruler.index.starts.count); alert.accessoryView = field
        alert.addButton(withTitle: toolText("跳转", "Go")); alert.addButton(withTitle: toolText("取消", "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn { _ = goToLine(Int(field.stringValue) ?? 0) }
    }
    func save(asNew: Bool = false) {
        guard worker == nil, open, isCurrent(), text.isEditable, let snapshot else { return }
        let contents = text.string
        guard asNew || hasUnsavedChanges else { return }
        guard let data = representation?.encode(contents) else {
            status.stringValue = toolText("当前编码无法无损保存这些字符。", "The selected encoding cannot preserve these characters."); return
        }
        guard data.count <= SFTPTextSnapshot.maximumBytes else {
            status.stringValue = toolText("编辑内容超过 2 MiB，未保存；请缩小内容或使用文件传输。", "Edited content exceeds 2 MiB and was not saved; reduce it or use file transfer."); return
        }
        var destination: SFTPRemotePath?
        if asNew {
            let initial = (snapshot.path.lastName?.utf8 ?? "edited.txt") + ".edited"
            let name: String?
            if let requestSaveAsName { name = requestSaveAsName(initial) }
            else {
                let field = NSTextField(string: initial); field.frame.size = NSSize(width: 500, height: 26)
                let alert = NSAlert(); alert.messageText = toolText("另存文件名（同一远端目录）", "Save As filename (same remote folder)"); alert.accessoryView = field
                alert.addButton(withTitle: toolText("另存", "Save As")); alert.addButton(withTitle: toolText("取消", "Cancel"))
                name = alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
            }
            guard let name else { return }
            do { destination = try snapshot.path.parent.appending(SFTPName(name)) }
            catch { status.stringValue = error.localizedDescription; return }
        } else if !snapshot.atomicSave {
            status.stringValue = toolText("服务端不支持原子替换，请使用另存。", "Atomic replacement unavailable; use Save As."); return
        }
        guard isCurrent(), contents == text.string else { return }
        let token = SFTPCancellation(); cancellation = token
        let endpoint = endpoint, target = destination, original = original
        status.stringValue = toolText("生成差异预览…", "Preparing diff…")
        worker = Task { [weak self] in
            let difference = await Task.detached(priority: .userInitiated) { TextDifference.make(original: original, edited: contents) }.value
            guard let self, self.open else { return }
            guard self.isCurrent(), !token.isCancelled, !Task.isCancelled else { self.finishOperation(); self.checkValidity(); return }
            let accepted = self.approveSave?(difference, (target ?? snapshot.path).display) ?? confirmTextSave(difference, path: self.endpoint.label + " · " + (target ?? snapshot.path).display)
            guard accepted, self.open, self.isCurrent(), !token.isCancelled, contents == self.text.string else {
                self.finishOperation(); self.status.stringValue = toolText("未保存；编辑内容已保留。", "Not saved; edits retained."); self.checkValidity(); return
            }
            self.status.stringValue = toolText("保存中…", "Saving…")
            let result = await Task.detached(priority: .userInitiated) { () -> Result<SFTPTextSnapshot, Error> in
                Result { let client = try SFTPClient(endpoint: endpoint, cancellation: token); defer { client.close() }; return try client.saveSmallFile(snapshot, data: data, saveAs: target) }
            }.value
            guard self.open else { return }
            self.finishOperation()
            guard self.isCurrent(), !token.isCancelled else { self.checkValidity(); return }
            switch result {
            case .success(let updated):
                self.snapshot = updated; self.original = contents; self.representation = SFTPTextDocument.decode(updated.data, as: self.selectedEncoding); self.pathTitle.stringValue = updated.path.display; self.pathTitle.toolTip = updated.path.display
                self.window?.title = self.endpoint.label + " · " + updated.path.display
                self.status.stringValue = toolText("已保存：", "Saved: ") + updated.path.display
            case .failure(let error): self.status.stringValue = error.localizedDescription
            }
            self.updateDocumentState()
        }
        updateDocumentState()
    }
    private func finishOperation() { worker = nil; cancellation = nil; updateDocumentState() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasUnsavedChanges || worker != nil else { return true }
        return approveDiscard?() ?? confirm(toolText("关闭文件编辑器？", "Close editor?"),
            toolText("未保存编辑将丢弃，进行中的操作将取消。", "Unsaved edits will be discarded and the current operation canceled."), accept: toolText("关闭", "Close"))
    }
    func windowWillClose(_ notification: Notification) {
        open = false; validityTimer?.invalidate(); validityTimer = nil
        cancellation?.cancel(); worker?.cancel(); worker = nil
        Self.retainedEditors.removeValue(forKey: editorID)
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
