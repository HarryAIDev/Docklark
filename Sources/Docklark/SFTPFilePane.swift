import AppKit
import SessionCore

struct SFTPDragEntry: Codable {
    let window: UUID
    let directory: SFTPRemotePath
    let name: SFTPName
}

@MainActor
final class SFTPFileTable: NSTableView {
    var contextMenu: ((Int) -> NSMenu)?
    var onPreview: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty, let onPreview { onPreview(); return }
        super.keyDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }
    override func drawBackground(inClipRect rect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            super.drawBackground(inClipRect: rect)
            // Keep unused space quiet, including after a live light/dark switch.
            let end = numberOfRows > 0 ? self.rect(ofRow: numberOfRows - 1).maxY : 0
            let top = max(rect.minY, end)
            NSColor.textBackgroundColor.setFill()
            NSRect(x: rect.minX, y: top, width: rect.width, height: max(0, rect.maxY - top)).fill()
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); needsDisplay = true
    }
}

@MainActor
final class SFTPFilePane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private static let remoteDrag = NSPasteboard.PasteboardType("com.docklark.sftp.remote-file.v2")
    let remote: Bool
    let dragIdentity: UUID
    let table = SFTPFileTable(frame: NSRect(x: 0, y: 0, width: 560, height: 300))
    let pathField = SFTPPathField()
    private let breadcrumbs = HorizontalBar(height: 24, overlayScrolling: true)
    private let icons = SFTPFileIconProvider()
    private let status = NSTextField(labelWithString: "")
    private var entries: [SFTPEntry] = []
    private var visible: [SFTPEntry] = []
    private var listingRevision = UUID()
    private var navigationButtons: [NSButton] = []
    private var createButton: NSButton?
    private var renameButton: NSButton?
    private var deleteButton: NSButton?
    private var editFileButton: NSButton?
    private var previewButton: NSButton?
    private var crossHostButton: NSButton?
    private var newFileButton: NSButton?
    private var treeButton: NSButton?
    private var transferButton: NSButton?
    private var chooseButton: NSButton?
    private let addressBar = SFTPAddressBackground()
    private(set) var directoryButton: ActionButton!
    private var hasListing = false
    private var paneStack: NSStackView?
    private var headingRow: NSStackView?
    private var navigationRow: NSStackView?
    private var actionsRow: NSStackView?
    private var actionsBar: NSView?
    private var padding: [NSLayoutConstraint] = []
    private var rowWidths: [(NSView, NSLayoutConstraint)] = []
    private var addressMinimumWidth: NSLayoutConstraint?
    private var compactTreeWidth: NSLayoutConstraint?
    private(set) var isCompact = false
    private var listingError: String?
    private(set) var remoteHome: SFTPRemotePath?
    var shortcutsStore: SFTPDirectoryShortcutsStore
    var directoryScope: SFTPDirectoryScope?
    var localLocations: () -> [SFTPDirectoryLocation] = { SFTPDirectoryLocation.localLocations() }
    var isSessionCurrent: () -> Bool = { true }
    var transferAvailable = true { didSet { updateControls() } }
    var chooseUploadAvailable = true { didSet { updateControls() } }
    var onChooseUpload: (() -> Void)?
    private(set) var location: SFTPRemotePath
    var directory: String { location.utf8 ?? location.display }
    private var pastedPath: SFTPRemotePath?
    private var pathWasEdited = false
    var showsHidden = false { didSet { filter() } }
    var available = true { didSet { updateControls() } }
    var busy = false { didSet { updateControls() } }
    var mayMutate = true { didSet { updateControls() } }
    var onNavigate: ((String) -> Void)?
    var onNavigatePath: ((SFTPRemotePath) -> Void)?
    var onTransfer: (([SFTPEntry]) -> Void)?
    var onUpload: (([URL]) -> Void)?
    var onDownload: (([SFTPRemotePath]) -> Void)?
    var onCreateDirectory: (() -> Void)?
    var onCreateFile: (() -> Void)?
    var onRename: ((SFTPEntry) -> Void)?
    var onEditFile: ((SFTPEntry) -> Void)?
    var onPreviewFile: ((SFTPEntry) -> Void)?
    var onCrossTransfer: (([SFTPEntry]) -> Void)?
    var onComposeFile: ((SFTPEntry) -> Void)?
    var onBrowseTree: (() -> Void)?
    var onDelete: (([SFTPEntry]) -> Void)?

    init(remote: Bool, path: String, dragIdentity: UUID, shortcutsStore: SFTPDirectoryShortcutsStore? = nil) {
        self.remote = remote; location = SFTPRemotePath(path); self.dragIdentity = dragIdentity
        self.shortcutsStore = shortcutsStore ?? SFTPDirectoryShortcutsStore(persists: false)
        directoryScope = remote ? nil : .local
        super.init(frame: .zero)
        let title = label(remote ? L10n.text("sftp_file_pane.remote_sftp") : L10n.text("sftp_file_pane.local_mac"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let transfer = ActionButton(remote ? L10n.text("sftp_file_pane.download_selected") : L10n.text("sftp_file_pane.upload_selected")) { [weak self] in
            guard let self, self.canInteract, self.transferAvailable, self.hasTransferableSelection else { return }
            self.onTransfer?(self.selectedEntries)
        }
        transferButton = transfer
        let heading = NSStackView(views: [title, NSView(), transfer]); heading.spacing = 8
        pathField.stringValue = path; pathField.toolTip = path
        pathField.placeholderString = remote ? L10n.text("sftp_file_pane.remote_absolute_path") : L10n.text("sftp_file_pane.local_folder")
        pathField.target = self; pathField.action = #selector(go); pathField.delegate = self
        if remote {
            pathField.onPastePath = { [weak self] path in
                guard let self, self.canInteract else { return }
                self.pastedPath = path; self.pathWasEdited = false; self.pathField.stringValue = path.display
                self.pathField.currentEditor()?.string = path.display
            }
        }
        pathField.isBordered = false; pathField.drawsBackground = false; pathField.font = .systemFont(ofSize: 12)
        pathField.cell?.usesSingleLineMode = true; pathField.lineBreakMode = .byTruncatingMiddle
        pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathField.setAccessibilityLabel(remote ? L10n.text("sftp_file_pane.remote_folder_path") : L10n.text("sftp_file_pane.local_folder_path"))
        let up = navigationButton(L10n.text("sftp_file_pane.parent"), symbol: "chevron.up") { [weak self] in
            guard let self else { return }; self.navigate(self.location.parent)
        }
        let home = navigationButton(L10n.text("sftp_file_pane.home"), symbol: "house") { [weak self] in
            guard let self else { return }; self.navigate(self.remote ? "." : NSHomeDirectory())
        }
        let refresh = navigationButton(L10n.text("sftp_file_pane.refresh"), symbol: "arrow.clockwise") { [weak self] in
            guard let self else { return }; self.navigate(self.location)
        }
        directoryButton = navigationButton(L10n.text("sftp.locations.menu"), symbol: "chevron.down") { [weak self] in
            guard let self, self.canInteract else { return }
            self.makeDirectoryMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: self.addressBar)
        }
        let folderIcon = NSImageView(image: SFTPDirectoryLocation.image(for: .folder))
        folderIcon.setAccessibilityElement(false)
        folderIcon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        folderIcon.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let address = NSStackView(views: [folderIcon, pathField, directoryButton]); address.spacing = 6
        pin(address, to: addressBar, inset: 4)
        addressBar.heightAnchor.constraint(equalToConstant: 34).isActive = true
        addressMinimumWidth = addressBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 180)
        addressMinimumWidth?.isActive = true
        navigationButtons = [up, home, refresh, directoryButton]
        let navigation = NSStackView(views: [up, home, refresh, addressBar]); navigation.spacing = 5
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 300))
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.borderType = .lineBorder; scroll.documentView = table
        table.delegate = self; table.dataSource = self; table.usesAlternatingRowBackgroundColors = true
        table.style = .fullWidth
        table.allowsMultipleSelection = true; table.rowHeight = 27; table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (id, name, width) in [("name", L10n.text("common.name"), 230.0), ("size", L10n.text("sftp_file_pane.size"), 74.0), ("kind", L10n.text("common.type"), 65.0), ("date", L10n.text("common.modified"), 138.0), ("permissions", toolText("权限", "Permissions"), 100.0), ("owner", "UID / GID", 86.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); column.title = name; column.width = width
            column.minWidth = id == "name" ? 130 : width
            column.resizingMask = id == "name" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(column)
        }
        table.target = self; table.doubleAction = #selector(openSelection)
        table.contextMenu = { [weak self] row in self?.makeContextMenu(row: row) ?? NSMenu() }
        table.setAccessibilityLabel(remote ? L10n.text("sftp_file_pane.remote_file_list") : L10n.text("sftp_file_pane.local_file_list"))
        table.registerForDraggedTypes(remote ? [.fileURL] : [Self.remoteDrag])
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(remote ? [] : .copy, forLocal: false)
        let create = ActionButton(L10n.text("sftp_file_pane.new_folder")) { [weak self] in
            guard let self, self.canMutate else { return }; self.onCreateDirectory?()
        }
        let rename = ActionButton(L10n.text("sftp_file_pane.rename")) { [weak self] in
            guard let self, self.canMutate, self.selectedEntries.count == 1, let item = self.selectedEntries.first else { return }
            self.onRename?(item)
        }
        let delete = ActionButton(L10n.text("common.delete_2")) { [weak self] in
            guard let self, self.canMutate, !self.selectedEntries.isEmpty else { return }; self.onDelete?(self.selectedEntries)
        }
        createButton = create; renameButton = rename; deleteButton = delete
        var actionViews: [NSView] = []
        if !remote {
            let choose = ActionButton(L10n.text("sftp.locations.choose_upload")) { [weak self] in
                guard let self, self.canInteract, self.chooseUploadAvailable else { return }; self.onChooseUpload?()
            }
            choose.toolTip = L10n.text("sftp_browser_window_controller.choose_files_folders_to_upload")
            choose.setAccessibilityLabel(choose.toolTip)
            chooseButton = choose; actionViews.append(choose)
        }
        if remote {
            let tree = ActionButton(toolText("目录树…", "Folder tree…")) { [weak self] in self?.onBrowseTree?() }
            let edit = ActionButton(toolText("预览／编辑…", "Preview / edit…")) { [weak self] in
                guard let self, self.canInteract, self.selectedEntries.count == 1, let entry = self.selectedEntries.first, entry.attributes.kind == .file else { return }; self.onEditFile?(entry)
            }
            let preview = ActionButton(toolText("快速预览", "Quick preview")) { [weak self] in self?.previewSelected() }
            preview.identifier = .init("Docklark.SFTP.Preview")
            previewButton = preview
            let cross = ActionButton(toolText("复制到主机…", "Copy to host…")) { [weak self] in
                guard let self, canInteract else { return }; onCrossTransfer?(selectedEntries)
            }
            cross.identifier = .init("Docklark.SFTP.CrossHost")
            crossHostButton = cross
            table.onPreview = { [weak self] in self?.previewSelected() }
            treeButton = tree; editFileButton = edit; actionViews += [tree, preview, edit, cross]
        }
        if remote {
            let newFile = ActionButton(toolText("新建文件…", "New file…")) { [weak self] in guard let self, canMutate else { return }; onCreateFile?() }
            newFile.identifier = .init("Docklark.SFTP.NewFile")
            newFileButton = newFile
            actionViews.append(newFile)
        }
        actionViews += [NSView(), create, rename, delete]
        let actions = NSStackView(views: actionViews); actions.spacing = 6
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        let actionBar = HorizontalBar(height: 30, overlayScrolling: true, row: actions); actionsBar = actionBar
        let root = NSStackView(views: [heading, breadcrumbs, navigation, scroll, actionBar, status])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 9
        paneStack = root; headingRow = heading; navigationRow = navigation; actionsRow = actions
        root.detachesHiddenViews = true
        root.translatesAutoresizingMaskIntoConstraints = false; addSubview(root)
        padding = [root.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                   trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: 10),
                   root.topAnchor.constraint(equalTo: topAnchor, constant: 10),
                   bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: 10)]
        NSLayoutConstraint.activate(padding)
        for child in [heading, breadcrumbs, navigation, scroll, actionBar, status] {
            let width = child.widthAnchor.constraint(equalTo: root.widthAnchor); width.isActive = true
            rowWidths.append((child, width))
        }
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        updateControls()
    }
    func setCompact(_ compact: Bool) {
        guard isCompact != compact else { return }; isCompact = compact
        headingRow?.isHidden = compact; breadcrumbs.isHidden = compact; actionsRow?.isHidden = compact; actionsBar?.isHidden = compact
        for (row, width) in rowWidths { width.isActive = !row.isHidden }
        paneStack?.spacing = compact ? 2 : 9
        addressMinimumWidth?.constant = compact ? 100 : 180
        padding.forEach { $0.constant = compact ? 2 : 10 }
        table.rowHeight = compact ? 18 : 27
        if let transferButton {
            (compact ? headingRow : navigationRow)?.removeArrangedSubview(transferButton)
            transferButton.removeFromSuperview()
            (compact ? navigationRow : headingRow)?.addArrangedSubview(transferButton)
            transferButton.title = compact ? (remote ? toolText("下载", "Download") : toolText("上传", "Upload"))
                : (remote ? L10n.text("sftp_file_pane.download_selected") : L10n.text("sftp_file_pane.upload_selected"))
        }
        if let treeButton {
            (compact ? actionsRow : navigationRow)?.removeArrangedSubview(treeButton); treeButton.removeFromSuperview()
            if compact { navigationRow?.addArrangedSubview(treeButton) } else { actionsRow?.insertArrangedSubview(treeButton, at: 0) }
            treeButton.image = compact ? NSImage(systemSymbolName: "folder", accessibilityDescription: treeButton.title) : nil
            treeButton.imagePosition = compact ? .imageOnly : .noImage
            treeButton.toolTip = treeButton.title; treeButton.setAccessibilityLabel(treeButton.title)
            if compactTreeWidth == nil { compactTreeWidth = treeButton.widthAnchor.constraint(equalToConstant: 26) }
            compactTreeWidth?.isActive = compact
        }
    }
    private func navigationButton(_ title: String, symbol: String, action: @escaping () -> Void) -> ActionButton {
        let button = ActionButton(title, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageOnly; button.isBordered = false; button.hoverFeedback.enabled = true
        button.toolTip = title; button.setAccessibilityLabel(title)
        button.widthAnchor.constraint(equalToConstant: 26).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return button
    }
    required init?(coder: NSCoder) { fatalError("Use init(remote:path:dragIdentity:)") }
    var selectedEntries: [SFTPEntry] { table.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil } }
    private var canInteract: Bool { available && !busy && isSessionCurrent() }
    private var canMutate: Bool { canInteract && hasListing && mayMutate }
    private var hasTransferableSelection: Bool {
        !selectedEntries.isEmpty && selectedEntries.allSatisfy { $0.attributes.kind == .file || $0.attributes.kind == .directory }
    }
    func show(path: String, entries: [SFTPEntry], isHome: Bool = false) {
        show(path: SFTPRemotePath(path), entries: entries, isHome: isHome)
    }
    func show(path: SFTPRemotePath, entries: [SFTPEntry], isHome: Bool = false) {
        icons.reset()
        if (!hasListing || location != path), let scope = directoryScope { shortcutsStore.recordVisit(path, in: scope) }
        if remote && isHome { remoteHome = path }
        var components: [SFTPRemotePath] = [], ancestor = path
        for _ in 0..<48 {
            components.insert(ancestor, at: 0)
            let next = ancestor.parent; if next == ancestor { break }; ancestor = next
        }
        breadcrumbs.replace(components.map { component in
            let button = ActionButton(component.lastName?.display ?? "/") { [weak self] in self?.navigate(component) }
            button.isBordered = false; button.toolTip = component.display; return button
        })
        location = path; pastedPath = nil; pathWasEdited = false; pathField.stringValue = path.display; pathField.toolTip = path.display
        self.entries = entries; hasListing = true; listingError = nil
        filter(); busy = false; updateStatus()
    }
    func showError(_ text: String) {
        // Never display an unverified destination beside the previous directory's entries.
        listingError = text; busy = false; pastedPath = nil; pathWasEdited = false; pathField.stringValue = location.display; pathField.toolTip = location.display
        updateStatus()
    }
    private func filter() {
        listingRevision = UUID()
        visible = entries.filter { showsHidden || !$0.rawName.isHidden }.sorted {
            if ($0.attributes.kind == .directory) != ($1.attributes.kind == .directory) { return $0.attributes.kind == .directory }
            let order = $0.rawName.display.localizedStandardCompare($1.rawName.display)
            return order == .orderedSame ? $0.rawName.rawBytes.lexicographicallyPrecedes($1.rawName.rawBytes) : order == .orderedAscending
        }
        table.deselectAll(nil); table.reloadData(); updateStatus(); updateControls()
    }
    private func updateStatus() {
        if busy { status.stringValue = L10n.text("sftp_file_pane.loading_folder") }
        else if let listingError { status.stringValue = listingError }
        else {
            status.stringValue = L10n.plural("sftp_file_pane.items", count: visible.count)
                + (selectedEntries.isEmpty ? "" : L10n.text("sftp.locations.selected", String(selectedEntries.count)))
                + (showsHidden ? L10n.text("sftp_file_pane.including_hidden_files") : "")
            let count = visible.filter { $0.rawName.needsConversion }.count
            if count > 0 { status.stringValue += L10n.text("sftp.names.escaped_count", String(count)) }
        }
        status.toolTip = status.stringValue
    }
    private func updateControls() {
        pathField.isEnabled = canInteract
        navigationButtons.forEach { $0.isEnabled = canInteract }
        transferButton?.isEnabled = canInteract && transferAvailable && hasTransferableSelection
        treeButton?.isEnabled = canInteract
        editFileButton?.isEnabled = canInteract && selectedEntries.count == 1 && selectedEntries.first?.attributes.kind == .file
        previewButton?.isEnabled = editFileButton?.isEnabled == true
        crossHostButton?.isEnabled = canInteract && hasTransferableSelection
        newFileButton?.isEnabled = canMutate
        chooseButton?.isEnabled = canInteract && chooseUploadAvailable
        createButton?.isEnabled = canMutate
        renameButton?.isEnabled = canMutate && selectedEntries.count == 1
        deleteButton?.isEnabled = canMutate && !selectedEntries.isEmpty
        updateStatus()
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateControls() }
    private func navigate(_ path: String) { navigate(SFTPRemotePath(path)) }
    private func navigate(_ path: SFTPRemotePath) {
        guard canInteract else { return }
        if let onNavigatePath { onNavigatePath(path) }
        else if let text = path.utf8 { onNavigate?(text) }
    }

    func makeDirectoryMenu() -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        menu.minimumWidth = max(260, min(360, addressBar.bounds.width))
        let revision = listingRevision, scope = directoryScope, current = location
        let store = shortcutsStore
        let saved = scope.map { store.shortcuts(for: $0) } ?? SFTPDirectoryShortcuts()
        func action(_ title: String, enabled: Bool = true, run: @escaping (SFTPFilePane) -> Void) -> NSMenuItem {
            let item = ActionMenuItem(title) { [weak self] in
                guard let self, self.canInteract, self.listingRevision == revision,
                      self.directoryScope == scope, self.location == current else { return }
                run(self)
            }
            item.isEnabled = canInteract && enabled
            return item
        }
        func section(_ title: String) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let heading = NSMenuItem(title: title, action: nil, keyEquivalent: ""); heading.isEnabled = false
            menu.addItem(heading)
        }
        func locationItem(_ title: String, path: SFTPRemotePath, icon: SFTPDirectoryLocation.Icon = .folder, matches: SFTPRemotePath? = nil) {
            let item = action(SFTPPath.display(title)) { $0.navigate(path) }
            item.image = SFTPDirectoryLocation.image(for: icon, localPath: remote ? nil : path.utf8)
            item.preferredImageVisibility = .visible
            item.toolTip = path.display; item.representedObject = path.utf8 ?? path.display
            item.state = hasListing && current == (matches ?? path) ? .on : .off
            menu.addItem(item)
        }
        if remote { section(L10n.text("sftp.locations.common")) }
        let locations = remote
            ? [SFTPDirectoryLocation(title: L10n.text("sftp_file_pane.home"), path: ".", icon: .home),
               SFTPDirectoryLocation(title: L10n.text("sftp.locations.root"), path: "/", icon: .server)]
            : localLocations()
        for entry in locations { locationItem(entry.title, path: SFTPRemotePath(entry.path), icon: entry.icon, matches: entry.path == "." ? remoteHome : nil) }
        section(L10n.text("sftp.locations.favorites"))
        if saved.favorites.isEmpty { menu.addItem(action(L10n.text("sftp.locations.no_favorites"), enabled: false) { _ in }) }
        for path in saved.favorites { locationItem(path.display, path: path) }
        section(L10n.text("sftp.locations.recent"))
        if saved.recent.isEmpty { menu.addItem(action(L10n.text("sftp.locations.no_recent"), enabled: false) { _ in }) }
        for path in saved.recent { locationItem(path.display, path: path) }
        menu.addItem(.separator())
        let favorite = saved.favorites.contains(current)
        menu.addItem(action(L10n.text(favorite ? "sftp.locations.unfavorite" : "sftp.locations.favorite"), enabled: hasListing && scope != nil) { _ in
            guard let scope else { return }; store.setFavorite(current, in: scope, saved: !favorite)
        })
        let remove = action(L10n.text("sftp.locations.remove_favorite"), enabled: !saved.favorites.isEmpty) { _ in }
        let removalMenu = NSMenu(); removalMenu.autoenablesItems = false
        for path in saved.favorites {
            removalMenu.addItem(action(SFTPPath.display(path)) { _ in
                guard let scope else { return }; store.setFavorite(path, in: scope, saved: false)
            })
        }
        remove.submenu = removalMenu; menu.addItem(remove)
        menu.addItem(action(L10n.text("sftp.locations.clear_recent"), enabled: !saved.recent.isEmpty) { _ in
            guard let scope else { return }; store.clearRecent(in: scope)
        })
        return menu
    }
    func makeContextMenu(row: Int) -> NSMenu {
        if visible.indices.contains(row) {
            if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        } else { table.deselectAll(nil) }
        let selected = selectedEntries, directory = self.location, revision = listingRevision
        let menu = NSMenu(); menu.autoenablesItems = false
        func item(_ title: String, enabled: Bool, mutation: Bool = false, action: @escaping (SFTPFilePane) -> Void) {
            let entry = ActionMenuItem(title) { [weak self] in
                guard let self, self.canInteract, self.location == directory,
                      self.listingRevision == revision, !mutation || self.canMutate else { return }
                action(self)
            }
            entry.isEnabled = canInteract && enabled && (!mutation || canMutate)
            menu.addItem(entry)
        }
        let transferable = !selected.isEmpty && selected.allSatisfy { $0.attributes.kind == .file || $0.attributes.kind == .directory }
        item(remote ? L10n.text("sftp_file_pane.download_selected_2") : L10n.text("sftp_file_pane.upload_selected_2"), enabled: transferable && transferAvailable) { if $0.transferAvailable { $0.onTransfer?(selected) } }
        if remote {
            if selected.count == 1, let entry = selected.first, entry.attributes.kind == .file, let name = entry.rawName.utf8, name.hasSuffix(".yaml") || name.hasSuffix(".yml") {
                item(toolText("使用 Compose 管理…", "Manage with Compose…"), enabled: true) { $0.onComposeFile?(entry) }
            }
            item(toolText("新建文件…", "New file…"), enabled: canMutate, mutation: true) { $0.onCreateFile?() }
            item(toolText("快速预览", "Quick preview"), enabled: selected.count == 1 && selected.first?.attributes.kind == .file) { $0.previewSelected() }
            item(toolText("复制到其他主机…", "Copy to another host…"), enabled: !selected.isEmpty) { $0.onCrossTransfer?(selected) }
            item(toolText("预览／编辑…", "Preview / edit…"), enabled: selected.count == 1 && selected.first?.attributes.kind == .file) { pane in
                if let entry = selected.first { pane.onEditFile?(entry) }
            }
        }
        item(L10n.text("sftp_file_pane.open_folder"), enabled: selected.count == 1 && selected.first?.attributes.kind == .directory) { pane in
            guard let entry = selected.first, let path = try? directory.appending(entry.rawName) else { return }
            pane.navigate(path)
        }
        item(L10n.text("sftp_file_pane.copy_full_path"), enabled: !selected.isEmpty) { _ in
            let paths = selected.compactMap { try? directory.appending($0.rawName) }
            SFTPPathPasteboard.write(paths, to: .general, remote: self.remote)
        }
        menu.addItem(.separator())
        item(L10n.text("sftp_file_pane.refresh"), enabled: true) { $0.navigate(directory) }
        item(L10n.text("sftp_file_pane.new_folder"), enabled: true, mutation: true) { $0.onCreateDirectory?() }
        item(L10n.text("sftp_file_pane.rename"), enabled: selected.count == 1, mutation: true) { pane in
            if let entry = selected.first { pane.onRename?(entry) }
        }
        item(L10n.text("common.delete_2"), enabled: !selected.isEmpty, mutation: true) { $0.onDelete?(selected) }
        return menu
    }
    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === pathField else { return }
        pathWasEdited = true; pastedPath = nil
    }
    func submittedPath() -> SFTPRemotePath {
        let text = pathField.stringValue
        if let pastedPath, Data(text.utf8) == Data(pastedPath.display.utf8) { return pastedPath }
        return !pathWasEdited && Data(text.utf8) == Data(location.display.utf8) ? location : SFTPRemotePath(text)
    }
    @objc private func go() { navigate(submittedPath()) }
    private func previewSelected() {
        guard canInteract, selectedEntries.count == 1, let entry = selectedEntries.first, entry.attributes.kind == .file else { return }
        onPreviewFile?(entry)
    }
    @objc private func openSelection() {
        guard canInteract, table.clickedRow >= 0, visible.indices.contains(table.clickedRow) else { return }
        let entry = visible[table.clickedRow]
        if entry.attributes.kind == .directory, let path = try? location.appending(entry.rawName) { navigate(path) }
        else if entry.attributes.kind == .file { if remote, onPreviewFile != nil { onPreviewFile?(entry) } else if transferAvailable { onTransfer?([entry]) } }
        else { message(L10n.text("sftp_file_pane.unsupported_file_type"), L10n.text("sftp_file_pane.symbolic_links_are_not_followed_and_device_files_are")) }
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
            cell.configure(name: item.rawName.display, image: icons.image(for: descriptor))
            if item.rawName.needsConversion {
                cell.toolTip = L10n.text("sftp.names.escaped_hint") + "\n" + item.rawName.hex
                cell.textField?.toolTip = cell.toolTip
            }
            return cell
        }
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 12); field.lineBreakMode = .byTruncatingMiddle
        switch tableColumn?.identifier.rawValue {
        case "size": field.stringValue = item.attributes.kind == .directory ? "—" : item.attributes.size.map(Self.bytes) ?? "—"
        case "kind": field.stringValue = Self.kind(item.attributes.kind)
        case "permissions": field.stringValue = item.attributes.permissions.map { String(format: "%04o", $0 & 0o7777) } ?? "—"
        case "owner": field.stringValue = (item.attributes.uid.map(String.init) ?? "—") + "/" + (item.attributes.gid.map(String.init) ?? "—")
        case "date":
            if let seconds = item.attributes.modified {
                field.stringValue = DateFormatter.localizedString(from: Date(timeIntervalSince1970: Double(seconds)), dateStyle: .short, timeStyle: .short)
            } else { field.stringValue = "—" }
        default: break
        }
        field.toolTip = field.stringValue; return field
    }
    static func bytes(_ count: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file) }
    private static func kind(_ kind: SFTPFileKind) -> String {
        switch kind { case .file: L10n.text("common.file"); case .directory: L10n.text("sftp_file_pane.folder"); case .symbolicLink: L10n.text("sftp_file_pane.symbolic_link"); case .other: L10n.text("sftp_file_pane.other") }
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard canInteract, visible.indices.contains(row) else { return nil }
        let entry = visible[row], item = NSPasteboardItem()
        guard entry.attributes.kind == .file || entry.attributes.kind == .directory else { return nil }
        if remote {
            let payload = SFTPDragEntry(window: dragIdentity, directory: location, name: entry.rawName)
            guard let data = try? JSONEncoder().encode(payload) else { return nil }; item.setData(data, forType: Self.remoteDrag)
        } else {
            item.setString(URL(fileURLWithPath: directory).appendingPathComponent(entry.name).absoluteString, forType: .fileURL)
        }
        return item
    }
    private func localURLs(_ info: any NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    private func remotePaths(_ info: any NSDraggingInfo) -> [SFTPRemotePath] {
        remotePaths(info.draggingPasteboard.pasteboardItems ?? [])
    }
    func remotePaths(_ items: [NSPasteboardItem]) -> [SFTPRemotePath] {
        items.compactMap {
            guard let data = $0.data(forType: Self.remoteDrag), data.count <= 32_768,
                  let payload = try? JSONDecoder().decode(SFTPDragEntry.self, from: data), payload.window == dragIdentity, payload.directory.isAbsolute else { return nil }
            return try? SFTPPath.join(payload.directory, payload.name)
        }
    }
    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard canInteract else { return [] }
        tableView.setDropRow(-1, dropOperation: .above) // Always the displayed directory, never a guessed hovered row.
        return (remote ? !localURLs(info).isEmpty : !remotePaths(info).isEmpty) ? .copy : []
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard canInteract else { return false }
        if remote { let urls = localURLs(info); guard !urls.isEmpty else { return false }; onUpload?(urls) }
        else { let paths = remotePaths(info); guard !paths.isEmpty else { return false }; onDownload?(paths) }
        return true
    }
}
