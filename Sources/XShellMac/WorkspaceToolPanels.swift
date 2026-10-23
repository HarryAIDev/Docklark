import AppKit
import SessionCore

@MainActor
final class WorkspaceToolPanels: NSViewController {
    private weak var workspace: SessionWindowController?
    private let vertical = NSSplitViewController()
    private let horizontal = NSSplitViewController()
    private var inspectorItem: NSSplitViewItem?
    private var filesItem: NSSplitViewItem?
    private var inspector: ResourceInspectorController?
    private var filesBrowser: SFTPBrowserWindowController?
    private var filesSession: UUID?
    private var inspectorWindow: NSWindowController?
    private var inspectorDivider: SplitDividerHandle?
    private var filesDivider: SplitDividerHandle?
    private var inspectorSize: NSLayoutConstraint?
    private var filesSize: NSLayoutConstraint?
    private var adjusting = false
    private var layingOutDividers = false
    init(workspace: SessionWindowController, terminal: NSView) {
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
        horizontal.splitView = WorkspaceSplitSurface()
        vertical.splitView = WorkspaceSplitSurface()
        horizontal.splitView.isVertical = true
        horizontal.splitView.dividerStyle = .thin
        vertical.splitView.isVertical = false
        vertical.splitView.dividerStyle = .thin
        let content = NSViewController()
        content.view = terminal
        horizontal.addSplitViewItem(NSSplitViewItem(viewController: content))
        vertical.addSplitViewItem(NSSplitViewItem(viewController: horizontal))
        for controller in [horizontal, vertical] {
            if controller.splitView !== controller.view { pin(controller.splitView, to: controller.view) }
            NotificationCenter.default.addObserver(
                self, selector: #selector(layoutDividers), name: NSSplitView.didResizeSubviewsNotification,
                object: controller.splitView)
        }
        addChild(vertical)
        view = NSView()
        pin(vertical.view, to: view)
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:terminal:)") }
    private var terminalMinimum: NSSize {
        guard let workspace else { return NSSize(width: 150, height: 110) }
        let size = workspace.layout.root.minimumSize(paneMinimums: workspace.paneMinimums)
        return NSSize(width: size.width, height: size.height)
    }
    func toggleInspector() {
        if let item = inspectorItem {
            inspectorSize?.isActive = false
            inspectorSize = nil
            horizontal.removeSplitViewItem(item)
            inspectorItem = nil
            inspector?.viewWillDisappear()
            inspector = nil
            inspectorDivider?.removeFromSuperview()
            inspectorDivider = nil
            return
        }
        guard let workspace else { return }
        let controller = ResourceInspectorController(sessionProvider: { [weak workspace] in workspace?.selected })
        if view.bounds.width < max(640, terminalMinimum.width + 280) {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 440, height: 700), styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false)
            window.title = toolText("SSH 资源详情", "SSH resources")
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            window.setContentSize(NSSize(width: 440, height: 700))
            inspectorWindow?.close()
            inspectorWindow = NSWindowController(window: window)
            inspectorWindow?.showWindow(nil)
            window.makeKeyAndOrderFront(nil)
            return
        }
        inspector = controller
        let item = NSSplitViewItem(viewController: controller)
        item.minimumThickness = 280
        item.maximumThickness = 480
        inspectorSize = controller.view.widthAnchor.constraint(equalToConstant: 340)
        inspectorSize?.priority = NSLayoutConstraint.Priority(999)
        inspectorSize?.isActive = true
        inspectorItem = item
        horizontal.addSplitViewItem(item)
        horizontal.view.layoutSubtreeIfNeeded()
        layoutDividers()
        controller.update()
    }
    func toggleFiles() {
        if filesItem != nil {
            hideFiles()
            return
        }
        guard let session = workspace?.selected, session.canOpenSFTP else {
            if let session = workspace?.selected { SFTPBrowserCoordinator.shared.open(session) }
            return
        }
        guard view.bounds.width >= 980, view.bounds.height >= max(470, terminalMinimum.height + 340) else {
            SFTPBrowserCoordinator.shared.open(session)
            return
        }
        let root = NSViewController()
        root.view = NSView()
        let title = label(session.endpointLabel, small: true)
        let container = NSView()
        let open = ActionButton(toolText("独立文件窗口", "Separate file window")) { [weak self, weak session] in
            guard let session else { return }
            self?.hideFiles()
            SFTPBrowserCoordinator.shared.open(session)
        }
        let close = ActionButton("×") { [weak self] in self?.hideFiles() }
        close.setAccessibilityLabel(toolText("收起文件面板", "Hide file panel"))
        let header = NSStackView(views: [title, NSView(), open, close])
        header.spacing = 8
        let stack = NSStackView(views: [header, container])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        pin(stack, to: root.view, inset: 4)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        container.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let item = NSSplitViewItem(viewController: root)
        item.minimumThickness = 340
        filesSize = root.view.heightAnchor.constraint(equalToConstant: 380)
        filesSize?.priority = NSLayoutConstraint.Priority(999)
        filesSize?.isActive = true
        filesItem = item
        vertical.addSplitViewItem(item)
        vertical.view.layoutSubtreeIfNeeded()
        layoutDividers()
        mountFiles(session, in: container)
        fileContainer = container
        fileTitle = title
    }
    private weak var fileContainer: NSView?
    private weak var fileTitle: NSTextField?
    private func mountFiles(_ session: SSHSession, in host: NSView) {
        filesBrowser?.onDetach = nil
        filesBrowser?.restoreWindow()
        host.subviews.forEach { $0.removeFromSuperview() }
        filesBrowser = SFTPBrowserCoordinator.shared.browser(for: session)
        filesSession = session.id
        filesBrowser?.embed(in: host, onDetach: { [weak self] in self?.hideFiles(restoring: false) })
        fileTitle?.stringValue = session.endpointLabel
    }
    private func hideFiles(restoring: Bool = true) {
        if restoring {
            filesBrowser?.onDetach = nil
            filesBrowser?.restoreWindow()
        }
        filesBrowser = nil
        filesSession = nil
        filesSize?.isActive = false
        filesSize = nil
        if let item = filesItem { vertical.removeSplitViewItem(item) }
        filesItem = nil
        filesDivider?.removeFromSuperview()
        filesDivider = nil
    }
    func refreshSession() {
        horizontal.splitViewItems.first?.minimumThickness = terminalMinimum.width
        vertical.splitViewItems.first?.minimumThickness = terminalMinimum.height
        layoutDividers()
        inspector?.update()
        guard filesItem != nil, let host = fileContainer else { return }
        guard let session = workspace?.selected, session.canOpenSFTP else {
            hideFiles()
            return
        }
        if session.id != filesSession || filesBrowser?.generation != session.inputGeneration {
            mountFiles(session, in: host)
        }
    }
    func closePanels() {
        hideFiles()
        inspectorWindow?.close()
        if let inspector { SessionMonitoringService.shared.release(inspector.demandID) }
    }
    @objc private func layoutDividers() {
        guard !layingOutDividers else { return }
        layingOutDividers = true
        defer { layingOutDividers = false }
        layoutDivider(in: horizontal.splitView, handle: &inspectorDivider,
                      size: inspectorSize, firstMinimum: terminalMinimum.width, secondMinimum: 280, secondMaximum: 480)
        layoutDivider(in: vertical.splitView, handle: &filesDivider,
                      size: filesSize, firstMinimum: terminalMinimum.height, secondMinimum: 340)
    }
    private func layoutDivider(in split: NSSplitView, handle: inout SplitDividerHandle?,
                               size: NSLayoutConstraint?, firstMinimum: CGFloat, secondMinimum: CGFloat,
                               secondMaximum: CGFloat? = nil) {
        guard split.arrangedSubviews.count == 2, let size else { return }
        let available = (split.isVertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
        let minimum = max(firstMinimum, secondMaximum.map { available - $0 } ?? firstMinimum)
        if handle == nil {
            split.arrangesAllSubviews = false
            let divider = SplitDividerHandle(split: split, firstMinimum: minimum, secondMinimum: secondMinimum)
            // An explicit panel size wins over AppKit's fallback size after dynamically adding an item.
            divider.onMove = { [weak split, weak size] position in
                guard let split, let size else { return }
                let space = (split.isVertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
                size.constant = space - position
                split.layoutSubtreeIfNeeded()
            }
            split.addSubview(divider)
            handle = divider
        }
        guard let handle else { return }
        handle.updateMinimums(first: minimum, second: secondMinimum)
        let first = split.arrangedSubviews[0].frame, second = split.arrangedSubviews[1].frame
        if split.isVertical {
            let center = (first.maxX + second.minX) / 2
            handle.frame = NSRect(x: center - 6, y: split.bounds.minY, width: 12, height: split.bounds.height)
        } else {
            let center = split.isFlipped ? (first.maxY + second.minY) / 2 : (first.minY + second.maxY) / 2
            handle.frame = NSRect(x: split.bounds.minX, y: center - 6, width: split.bounds.width, height: 12)
        }
        split.window?.invalidateCursorRects(for: handle)
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        guard !adjusting else { return }
        adjusting = true
        defer { adjusting = false }
        if filesItem != nil && (view.bounds.width < 980 || view.bounds.height < max(450, terminalMinimum.height + 340))
        {
            hideFiles()
        }
        if inspectorItem != nil && view.bounds.width < max(600, terminalMinimum.width + 280) { toggleInspector() }
        layoutDividers()
    }
}
