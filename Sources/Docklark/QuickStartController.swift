import AppKit
import SessionCore

@MainActor
enum WorkspaceTabContent {
    case home(QuickStartController)
    case ssh(SSHSession)
    var id: UUID { switch self { case .home(let home): home.id; case .ssh(let session): session.id } }
    var session: SSHSession? { if case .ssh(let session) = self { session } else { nil } }
    var home: QuickStartController? { if case .home(let home) = self { home } else { nil } }
    var appearance: WorkspaceTabAppearance {
        switch self { case .home(let home): home.tabAppearance; case .ssh(let session): session.tabAppearance }
    }
    var isLocked: Bool { session?.isLocked ?? home?.isLocked ?? false }
    func setLocked(_ value: Bool) {
        session?.isLocked = value; home?.isLocked = value
    }
}

@MainActor
final class QuickStartController: NSViewController, NSComboBoxDelegate {
    let id = UUID()
    let tabAppearance = WorkspaceTabAppearance()
    var isLocked = false
    var restoredProfileID: UUID?
    var restoredName: String?
    var restoredDisplayName: String? {
        guard let restoredName, !restoredName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return restoredName
    }
    var tabTitle: String { restoredDisplayName ?? L10n.text("common.new_tab") }
    weak var workspace: SessionWindowController?
    let addressField = NSComboBox(frame: .zero)
    private let scroll = NSScrollView()
    private let document = QuickStartDocument()
    private let titleLabel = label(L10n.text("quick_start.title"))
    private let subtitle = label(L10n.text("common.quick_connect"), small: true)
    private let emptyLabel = label(L10n.text("quick_start_controller.add_a_connection_in_connection_manager_or_enter_an"))
    private var manageButton: ActionButton!
    private var tiles: [ActionButton] = []
    private var sectionLabels: [NSTextField] = []
    private var rowProfiles: [ConnectionProfile] = []
    private var createButton: ActionButton!
    private var suggestions: [ConnectionProfile] = []
    private var rebuildingSuggestions = false
    var requestUsername: ((QuickConnectTarget) -> String?)?
    var hoverLocation: (NSWindow) -> NSPoint = { $0.mouseLocationOutsideOfEventStream }

    init(workspace: SessionWindowController) {
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
        view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay; scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.documentView = document; pin(scroll, to: view)
        document.onLayout = { [weak self] in self?.layoutContents() }
        titleLabel.font = .systemFont(ofSize: 23, weight: .semibold); titleLabel.textColor = .secondaryLabelColor
        subtitle.textColor = .secondaryLabelColor
        emptyLabel.textColor = .secondaryLabelColor; emptyLabel.alignment = .center
        addressField.placeholderString = L10n.text("quick_start_controller.search_connections_or_enter_user_host_22")
        addressField.font = .systemFont(ofSize: 14); addressField.numberOfVisibleItems = 8
        addressField.completes = false; addressField.delegate = self
        addressField.target = self; addressField.action = #selector(connectInput)
        addressField.setAccessibilityLabel(L10n.text("quick_start_controller.quick_connect_address_or_saved_connection"))
        manageButton = ActionButton("") { [weak self] in self?.workspace?.onManageConnections?() }
        manageButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: L10n.text("common.connection_manager"))
        manageButton.toolTip = L10n.text("common.connection_manager")
        manageButton.setAccessibilityLabel(manageButton.toolTip)
        installHover(on: manageButton)
        createButton = ActionButton(toolText("新建连接", "New connection")) { [weak self] in self?.workspace?.createConnection() }
        createButton.identifier = .init("Docklark.Home.NewConnection")
        document.addSubview(createButton)
        for child in [titleLabel, subtitle, addressField, manageButton!, emptyLabel] { document.addSubview(child) }
        NotificationCenter.default.addObserver(self, selector: #selector(recentChanged(_:)), name: RecentConnectionsStore.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        reload()
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:)") }
    override func viewDidLayout() { super.viewDidLayout(); layoutContents() }
    override func viewDidAppear() { super.viewDidAppear(); reload() }
    override func viewWillDisappear() { clearButtonHover(); HoverTooltipController.shared.dismiss(in: view); super.viewWillDisappear() }
    private func installHover(on button: ActionButton) {
        button.hoverFeedback.enabled = true
        button.hoverFeedback.reconcileHover = { [weak self] animated in self?.reconcileButtonHover(animated: animated) }
    }
    private func clearButtonHover() {
        for button in tiles + [manageButton].compactMap({ $0 }) { button.hoverFeedback.setHovered(false, animated: false) }
    }
    @objc private func scrolled(_ note: Notification) { reconcileButtonHover() }
    func reconcileButtonHover(animated: Bool = false) {
        guard let window = view.window, !view.isHiddenOrHasHiddenAncestor else { clearButtonHover(); return }
        let buttons = tiles + [manageButton].compactMap { $0 }
        let location = hoverLocation(window)
        var hit = workspaceHoverHit(in: window, at: location)
        var hovered: ActionButton?
        while let current = hit {
            if let button = current as? ActionButton, buttons.contains(where: { $0 === button }), button.isEnabled,
               !button.isHiddenOrHasHiddenAncestor, button.visibleRect.contains(button.convert(location, from: nil)) {
                hovered = button; break
            }
            hit = current.superview
        }
        for button in buttons where button !== hovered { button.hoverFeedback.setHovered(false, animated: false) }
        hovered?.hoverFeedback.setHovered(true, animated: animated)
    }
    @objc private func recentChanged(_ note: Notification) {
        guard let store = note.object as? RecentConnectionsStore, store === workspace?.recents else { return }
        reload()
    }
    func reload() {
        guard let workspace else { return }
        clearButtonHover(); HoverTooltipController.shared.dismiss(in: document)
        tiles.forEach { $0.removeFromSuperview() }; sectionLabels.forEach { $0.removeFromSuperview() }; sectionLabels = []
        let pending = restoredProfileID.flatMap { id in workspace.store.value.connections.first { $0.id == id } }
        titleLabel.stringValue = restoredDisplayName.map { toolText("待连接 · ", "Ready to connect · ") + $0 } ?? L10n.text("quick_start.title")
        subtitle.stringValue = restoredProfileID != nil && pending == nil ? toolText("连接资料不可用，请选择或新建连接", "Connection reference is unavailable; choose or create a connection") : toolText("选择连接或输入 SSH 地址", "Choose a connection or enter an SSH address")
        rowProfiles = pending.map { [$0] } ?? workspace.recents.value.profiles(in: workspace.store.value)
        var lastSection = ""
        tiles = rowProfiles.map { profile in
            let section = pending != nil ? toolText("恢复的连接", "Restored connection") : workspace.recents.value.isRecent(profile, catalog: workspace.store.value) ? toolText("最近使用", "Recent") : toolText("收藏", "Favorites")
            let heading = label(section == lastSection ? "" : section, small: true)
            lastSection = section; sectionLabels.append(heading); document.addSubview(heading)
            let button = ActionButton(profile.name) { [weak self] in self?.connect(profile) }
            button.identifier = .init("Docklark.Home.Connection." + profile.id.uuidString)
            button.isBordered = false; button.imagePosition = .imageLeading; button.imageScaling = .scaleProportionallyDown
            button.image = NSImage(systemSymbolName: profile.favorite ? "star.fill" : "terminal", accessibilityDescription: nil)
            button.image?.size = NSSize(width: 20, height: 20)
            button.alignment = .left
            let content = NSMutableAttributedString(string: profile.name, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor])
            content.append(NSAttributedString(string: "\n\(profile.username)@\(profile.host):\(profile.port)", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]))
            let used = workspace.recents.value.usedAt(profile, catalog: workspace.store.value)?.formatted(date: .abbreviated, time: .shortened) ?? ""
            content.append(NSAttributedString(string: "\n" + ConnectionFolder.displayPath(profile.group) + (used.isEmpty ? "" : "  ·  " + used), attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
            button.attributedTitle = content
            button.cell?.wraps = true; button.cell?.lineBreakMode = .byTruncatingMiddle
            button.font = .systemFont(ofSize: 12); button.toolTip = "\(profile.name)\n\(profile.username)@\(profile.host):\(profile.port)"
            button.setAccessibilityLabel(button.toolTip)
            installHover(on: button)
            document.addSubview(button); return button
        }
        emptyLabel.isHidden = !tiles.isEmpty; updateSuggestions(); layoutContents()
    }
    private func layoutContents() {
        let viewportWidth = scroll.contentView.bounds.width
        let horizontal = viewportWidth < 400
        if scroll.hasHorizontalScroller != horizontal { scroll.hasHorizontalScroller = horizontal }
        let width = max(400, viewportWidth)
        guard width > 0 else { return }
        let contentWidth = min(800, max(240, width - 56))
        let left = max(16, (width - contentWidth) / 2)
        let top: CGFloat = min(76, max(28, scroll.contentSize.height * 0.1))
        let columns = contentWidth >= 700 ? 2 : 1
        let tileWidth = (contentWidth - CGFloat(columns - 1) * 12) / CGFloat(columns)
        titleLabel.frame = NSRect(x: left, y: top, width: contentWidth, height: 30)
        subtitle.frame = NSRect(x: left, y: top + 34, width: contentWidth, height: 20)
        let createWidth: CGFloat = L10n.language == .english ? 132 : 100
        addressField.frame = NSRect(x: left, y: top + 64, width: contentWidth - createWidth - 50, height: 32)
        manageButton.frame = NSRect(x: left + contentWidth - createWidth - 42, y: top + 65, width: 34, height: 28)
        createButton.frame = NSRect(x: left + contentWidth - createWidth, y: top + 65, width: createWidth, height: 28)
        var rowY = top + 112, column = 0
        for (index, tile) in tiles.enumerated() {
            let heading = sectionLabels[index]
            if !heading.stringValue.isEmpty {
                if column > 0 { rowY += 68; column = 0 }
                heading.frame = NSRect(x: left, y: rowY, width: contentWidth, height: 24); rowY += 28
            } else { heading.frame = .zero }
            tile.frame = NSRect(x: left + CGFloat(column) * (tileWidth + 12), y: rowY, width: tileWidth, height: 64)
            column += 1
            if column == columns { rowY += 68; column = 0 }
        }
        if column > 0 { rowY += 68 }
        let height = max(scroll.contentSize.height, rowY + 24)
        if document.frame.size != NSSize(width: width, height: height) { document.frame.size = NSSize(width: width, height: height) }
        emptyLabel.frame = NSRect(x: left, y: top + 126, width: contentWidth, height: 24)
        reconcileButtonHover()
    }
    func focus() { view.window?.makeFirstResponder(addressField); addressField.scrollToVisible(addressField.bounds) }
    func controlTextDidChange(_ obj: Notification) { updateSuggestions() }
    private func suggestionTitle(_ profile: ConnectionProfile) -> String { "\(profile.name)  ·  \(profile.username)@\(profile.host):\(profile.port)" }
    private func matches(_ profile: ConnectionProfile, text: String) -> Bool {
        profile.matches(text) || ("ssh://" + QuickConnectTarget(profile: profile).address).localizedCaseInsensitiveContains(text)
    }
    private func updateSuggestions() {
        guard !rebuildingSuggestions else { return }; rebuildingSuggestions = true
        defer { rebuildingSuggestions = false }
        let text = addressField.stringValue
        suggestions = Array((workspace?.store.value.connections ?? []).filter { matches($0, text: text) }.prefix(50))
        addressField.removeAllItems(); addressField.addItems(withObjectValues: suggestions.map(suggestionTitle))
        addressField.stringValue = text
    }
    private func connect(_ profile: ConnectionProfile) {
        guard let workspace, workspace.tab(id) != nil else { return }
        workspace.select(id); workspace.open(profile)
    }
    @objc func connectInput() {
        let text = addressField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let workspace else { return }
        if let profile = workspace.store.value.connections.first(where: { suggestionTitle($0) == text }) { connect(profile); return }
        let matches = workspace.store.value.connections.filter { matches($0, text: text) }
        if matches.count == 1 { connect(matches[0]); return }
        if matches.count > 1 {
            let menu = NSMenu()
            for profile in matches.prefix(50) {
                let item = NSMenuItem(title: suggestionTitle(profile), action: #selector(chooseConnection(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = profile; menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: addressField.bounds.height), in: addressField); return
        }
        do {
            let target = try QuickConnectTarget(text)
            var username = target.username
            if username == nil {
                if let requestUsername { username = requestUsername(target) }
                else {
                    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
                    let alert = NSAlert(); alert.messageText = L10n.text("quick_start_controller.ssh_username"); alert.informativeText = target.address
                    alert.accessoryView = field; alert.addButton(withTitle: L10n.text("common.connect")); alert.addButton(withTitle: L10n.text("common.cancel"))
                    alert.window.initialFirstResponder = field
                    guard alert.runModal() == .alertFirstButtonReturn else { return }; username = field.stringValue
                }
                guard username != nil else { return }
            }
            connect(try target.profile(username: username))
        } catch { message(L10n.text("quick_start_controller.unable_to_connect"), error.localizedDescription) }
    }
    @objc private func chooseConnection(_ item: NSMenuItem) {
        if let profile = item.representedObject as? ConnectionProfile { connect(profile) }
    }
}

@MainActor
private final class QuickStartDocument: NSView {
    var onLayout: (() -> Void)?
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); onLayout?() }
}
