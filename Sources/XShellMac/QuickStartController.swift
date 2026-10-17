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
    weak var workspace: SessionWindowController?
    let addressField = NSComboBox(frame: .zero)
    private let scroll = NSScrollView()
    private let document = QuickStartDocument()
    private let titleLabel = label(L10n.text("quick_start.title"))
    private let subtitle = label(L10n.text("common.quick_connect"), small: true)
    private let emptyLabel = label(L10n.text("quick_start_controller.add_a_connection_in_connection_manager_or_enter_an"))
    private var manageButton: ActionButton!
    private var tiles: [ActionButton] = []
    private var suggestions: [ConnectionProfile] = []
    private var rebuildingSuggestions = false
    var requestUsername: ((QuickConnectTarget) -> String?)?
    var hoverLocation: (NSWindow) -> NSPoint = { $0.mouseLocationOutsideOfEventStream }

    init(workspace: SessionWindowController) {
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
        view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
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
        tiles.forEach { $0.removeFromSuperview() }
        let source = BrandArtwork.image(dark: view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua, pixels: 128)
            ?? NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: nil)
        tiles = workspace.recents.value.profiles(in: workspace.store.value).map { profile in
            let button = ActionButton(profile.name) { [weak self] in self?.connect(profile) }
            button.isBordered = false; button.imagePosition = .imageAbove; button.imageScaling = .scaleProportionallyDown
            button.image = source?.copy() as? NSImage; button.image?.size = NSSize(width: 48, height: 48)
            button.cell?.wraps = true; button.cell?.lineBreakMode = .byTruncatingMiddle
            button.font = .systemFont(ofSize: 12); button.toolTip = "\(profile.name)\n\(profile.username)@\(profile.host):\(profile.port)"
            button.setAccessibilityLabel(button.toolTip)
            installHover(on: button)
            document.addSubview(button); return button
        }
        emptyLabel.isHidden = !tiles.isEmpty; updateSuggestions(); layoutContents()
    }
    private func layoutContents() {
        let width = max(272, scroll.contentSize.width)
        guard width > 0 else { return }
        let contentWidth = min(650, max(240, width - 56))
        let left = max(16, (width - contentWidth) / 2)
        let columns = max(1, min(5, Int(contentWidth / 120)))
        let rows = (tiles.count + columns - 1) / columns
        let top: CGFloat = min(76, max(28, scroll.contentSize.height * 0.1))
        let height = max(scroll.contentSize.height, top + 114 + CGFloat(max(1, rows)) * 116 + 24)
        if document.frame.size != NSSize(width: width, height: height) { document.frame.size = NSSize(width: width, height: height) }
        titleLabel.frame = NSRect(x: left, y: top, width: 230, height: 30)
        subtitle.frame = NSRect(x: left + 240, y: top + 9, width: max(0, contentWidth - 240), height: 20)
        addressField.frame = NSRect(x: left, y: top + 42, width: contentWidth - 48, height: 32)
        manageButton.frame = NSRect(x: left + contentWidth - 40, y: top + 43, width: 34, height: 28)
        for (index, tile) in tiles.enumerated() {
            let cellWidth = contentWidth / CGFloat(columns)
            tile.frame = NSRect(x: left + CGFloat(index % columns) * cellWidth, y: top + 108 + CGFloat(index / columns) * 116,
                                width: cellWidth - 6, height: 100)
        }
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
