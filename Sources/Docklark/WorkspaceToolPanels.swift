import AppKit
import SessionCore

@MainActor
final class WorkspaceToolPanels: NSViewController {
    private weak var workspace: SessionWindowController?
    private let vertical = NSSplitViewController()
    private let horizontal = NSSplitViewController()
    private let assistantSplit = NSSplitViewController()
    private let navigation = NSSplitViewController()
    private var connectionSidebar: NSSplitViewItem?
    private var wantsSidebar = false
    private var inspectorItem: NSSplitViewItem?
    private var filesItem: NSSplitViewItem?
    private var inspector: ResourceInspectorController?
    private(set) var filesBrowser: SFTPBrowserWindowController?
    private var filesSession: UUID?
    private var inspectorWindow: NSWindowController?
    private(set) var assistant: AIAssistantController?
    private var assistantWindow: AIAssistantWindowController?
    private var assistantItem: NSSplitViewItem?
    private var assistantSize: NSLayoutConstraint?
    private var assistantDivider: SplitDividerHandle?
    private var wantsAssistant = false
    private var preferredAssistantWidth: CGFloat
    private var inspectorDivider: SplitDividerHandle?
    private var filesDivider: SplitDividerHandle?
    private var inspectorSize: NSLayoutConstraint?
    private var filesSize: NSLayoutConstraint?
    private var fileContainer: NSView?
    private var adjusting = false
    private var layingOutDividers = false
    private var wantsInspector: Bool
    private var wantsFiles: Bool
    private let preferences: WorkspacePanelPreferences
    private var preferredInspectorWidth: CGFloat
    private var preferredFilesHeight: CGFloat
    private(set) var preset: WorkspacePresentationPreset
    var connectionSidebarVisible: Bool { connectionSidebar?.isCollapsed == false }
    var inspectorVisible: Bool { inspectorItem != nil || inspectorWindow?.window?.isVisible == true }
    var filesVisible: Bool { filesItem != nil }
    var assistantVisible: Bool { assistantItem != nil || assistantWindow?.window?.isVisible == true }
    var assistantEmbedded: Bool { assistantItem != nil }
    var canToggleFiles: Bool { filesVisible || workspace?.selected.map(canShowFiles) == true }
    var savedPanelVisibility: (sidebar: Bool, resources: Bool, files: Bool, assistant: Bool) { (wantsSidebar, wantsInspector, wantsFiles, wantsAssistant) }
    func restorePanelVisibility(sidebar: Bool?, resources: Bool?, files: Bool?, assistant: Bool? = nil) {
        preferredAssistantWidth = preferences.assistantWidth
        if let sidebar, wantsSidebar != sidebar { toggleConnectionSidebar() }
        if let assistant { wantsAssistant = assistant }
        if let resources { wantsInspector = resources }; if let files { wantsFiles = files }; reconcile()
    }
    #if DEBUG
    private var offlineBrowser: SFTPBrowserWindowController?
    func installOfflineBrowser(_ browser: SFTPBrowserWindowController) {
        guard Bundle.main.object(forInfoDictionaryKey: "DocklarkOfflinePreview") as? Bool == true,
              workspace?.allowsConnections == false else { return }
        offlineBrowser = browser
    }
    #endif
    private func browserFor(_ session: SSHSession) -> SFTPBrowserWindowController? {
        #if DEBUG
        if let offlineBrowser { return offlineBrowser }
        #endif
        return SFTPBrowserCoordinator.shared.browser(for: session)
    }
    private func canShowFiles(_ session: SSHSession) -> Bool {
        #if DEBUG
        if offlineBrowser != nil { return true }
        #endif
        return session.canOpenSFTP
    }
    private func browserMatches(_ session: SSHSession) -> Bool {
        #if DEBUG
        if let offlineBrowser { return filesBrowser === offlineBrowser }
        #endif
        return filesBrowser?.generation == session.inputGeneration
    }

    init(workspace: SessionWindowController, terminal: NSView) {
        self.workspace = workspace; preferences = workspace.panelPreferences
        preferredInspectorWidth = preferences.inspectorWidth; preferredFilesHeight = preferences.filesHeight
        preferredAssistantWidth = preferences.assistantWidth
        preset = preferences.preset; wantsInspector = preset == .operations; wantsFiles = preset == .operations
        super.init(nibName: nil, bundle: nil)
        horizontal.splitView = WorkspaceSplitSurface(); vertical.splitView = WorkspaceSplitSurface(); assistantSplit.splitView = WorkspaceSplitSurface()
        assistantSplit.splitView.isVertical = true; assistantSplit.splitView.dividerStyle = .thin
        horizontal.splitView.isVertical = true; horizontal.splitView.dividerStyle = .thin
        vertical.splitView.isVertical = false; vertical.splitView.dividerStyle = .thin
        let content = NSViewController(); content.view = terminal
        vertical.addSplitViewItem(NSSplitViewItem(viewController: content))
        assistantSplit.addSplitViewItem(NSSplitViewItem(viewController: vertical))
        horizontal.addSplitViewItem(NSSplitViewItem(viewController: assistantSplit))
        for controller in [horizontal, vertical, assistantSplit] {
            if controller.splitView !== controller.view { pin(controller.splitView, to: controller.view) }
            NotificationCenter.default.addObserver(self, selector: #selector(layoutDividers), name: NSSplitView.didResizeSubviewsNotification, object: controller.splitView)
        }
        navigation.splitView = WorkspaceSplitSurface()
        navigation.splitView.isVertical = true; navigation.splitView.dividerStyle = .thin
        navigation.addSplitViewItem(NSSplitViewItem(viewController: horizontal))
        if navigation.splitView !== navigation.view { pin(navigation.splitView, to: navigation.view) }
        addChild(navigation); view = NSView(); pin(navigation.view, to: view)
    }
    func toggleConnectionSidebar() {
        wantsSidebar.toggle()
        if wantsSidebar, connectionSidebar == nil, let workspace {
            let item = NSSplitViewItem(sidebarWithViewController: WorkspaceConnectionSidebar(workspace: workspace))
            item.minimumThickness = 220; item.maximumThickness = 320; item.canCollapse = true
            connectionSidebar = item; navigation.insertSplitViewItem(item, at: 0)
        }
        connectionSidebar?.isCollapsed = !wantsSidebar
        reconcile()
        workspace?.commandToolbar?.refresh()
    }
    required init?(coder: NSCoder) { fatalError("Use init(workspace:terminal:)") }
    private var terminalMinimum: NSSize {
        guard let workspace else { return NSSize(width: 150, height: 110) }
        let size = workspace.layout.root.minimumSize(paneMinimums: workspace.paneMinimums)
        return NSSize(width: size.width, height: size.height)
    }
    private var preferredTerminalHeight: CGFloat {
        guard let workspace, workspace.layout.panes.count == 1, let terminal = workspace.selected?.terminal else { return max(300, terminalMinimum.height) }
        let frame = terminal.getOptimalFrameSize(cols: 15, rows: 18)
        let chrome = (workspace.viewPreferences.isVisible(.tabs) ? 30.0 : 0) + 3 + (workspace.viewPreferences.isVisible(.monitor) ? 38.0 : 0)
        return max(terminalMinimum.height, ceil(frame.height + chrome))
    }
    private var centerMinimumWidth: CGFloat { max(terminalMinimum.width, wantsFiles ? 600 : 150) }
    private var contentAvailableWidth: CGFloat { view.bounds.width - (connectionSidebar?.isCollapsed == false ? max(220, connectionSidebar?.viewController.view.bounds.width ?? 0) : 0) }
    private var canEmbedFiles: Bool { contentAvailableWidth >= max(600, terminalMinimum.width) && view.bounds.height >= preferredTerminalHeight + 221 }
    func applyPreset(_ value: WorkspacePresentationPreset) {
        preset = value; preferences.preset = value
        wantsInspector = value == .operations; wantsFiles = value == .operations
        inspectorWindow?.close(); reconcile()
    }
    func toggleInspector() {
        if inspectorVisible { wantsInspector = false; hideInspector(); inspectorWindow?.close(); return }
        wantsInspector = true; reconcile()
        if !inspectorVisible, let workspace {
            let controller = makeInspector(workspace)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 700), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = toolText("SSH 资源详情", "SSH resources"); window.isReleasedWhenClosed = false
            window.contentViewController = controller; window.setContentSize(NSSize(width: 440, height: 700))
            inspectorWindow = NSWindowController(window: window); inspectorWindow?.showWindow(nil); window.makeKeyAndOrderFront(nil)
        }
    }
    func toggleAssistant() {
        wantsAssistant.toggle()
        reconcile()
        workspace?.commandToolbar?.refresh()
    }
    func showAssistant(selection: String, target: AITerminalTarget) {
        wantsAssistant = true; reconcile()
        assistant?.offerSelection(selection, target: target)
    }
    private func assistantController() -> AIAssistantController? {
        if let assistant { return assistant }
        guard let workspace else { return nil }
        let controller = AIAssistantController(workspace: workspace); assistant = controller; return controller
    }
    private func hideEmbeddedAssistant() {
        assistantSize?.isActive = false; assistantSize = nil
        if let item = assistantItem { assistantSplit.removeSplitViewItem(item) }
        assistantItem = nil; assistantDivider?.removeFromSuperview(); assistantDivider = nil
    }
    private func reconcileAssistant(embed: Bool, width: CGFloat) {
        guard wantsAssistant else {
            hideEmbeddedAssistant(); assistantWindow?.window?.orderOut(nil); assistantWindow?.window?.contentViewController = nil; return
        }
        guard let controller = assistantController() else { return }
        if embed {
            if assistantItem == nil {
                assistantWindow?.window?.orderOut(nil); assistantWindow?.window?.contentViewController = nil
                let item = NSSplitViewItem(viewController: controller); item.minimumThickness = 360; item.maximumThickness = 720
                assistantSize = controller.view.widthAnchor.constraint(equalToConstant: width)
                assistantSize?.priority = .init(999); assistantSize?.isActive = true
                assistantItem = item; assistantSplit.addSplitViewItem(item)
            }
            assistantSize?.constant = width
        } else {
            hideEmbeddedAssistant()
            if assistantWindow == nil {
                let window = AIAssistantWindowController()
                window.onClose = { [weak self] in self?.wantsAssistant = false; self?.workspace?.commandToolbar?.refresh() }
                assistantWindow = window
            }
            if let window = assistantWindow?.window, window.contentViewController !== controller {
                // AppKit otherwise adopts the embedded view's frame and shrinks the floating window.
                let size = window.contentLayoutRect.size
                window.contentViewController = controller
                window.setContentSize(NSSize(width: max(360, size.width), height: max(480, size.height)))
            }
            if assistantWindow?.window?.isVisible != true { assistantWindow?.showWindow(nil) }
        }
    }
    func toggleFiles() {
        guard canToggleFiles else { return }
        if filesVisible { wantsFiles = false; hideFiles(); return }
        wantsFiles = true; reconcile()
        if !filesVisible, let session = workspace?.selected {
            guard let browser = browserFor(session) else {
                SFTPBrowserCoordinator.shared.open(session); return
            }
            browser.showPresentationNotice(toolText("当前工作区空间不足或会话不可用，已打开独立文件窗口。", "The workspace is too small or the session is unavailable; files opened in a separate window."))
            browser.restoreWindow(); browser.present()
        }
    }
    private func makeInspector(_ workspace: SessionWindowController) -> ResourceInspectorController {
        let controller = ResourceInspectorController(sessionProvider: { [weak workspace] in workspace?.selected })
        controller.onAnalyze = { [weak self] snapshot in
            guard let self else { return }; wantsAssistant = true; reconcile()
            assistantController()?.offerResourceSnapshot(snapshot)
        }
        controller.onOpenProcesses = { [weak workspace] in
            guard let workspace else { return }
            ToolCenterCoordinator.shared.show(store: workspace.store, page: .processes, workspace: workspace, session: workspace.selected)
        }
        return controller
    }
    private func showInspector() {
        guard inspectorItem == nil, let workspace else { return }
        inspectorWindow?.close()
        let controller = makeInspector(workspace); inspector = controller
        let item = NSSplitViewItem(viewController: controller); item.minimumThickness = 280; item.maximumThickness = 480
        inspectorSize = controller.view.widthAnchor.constraint(equalToConstant: min(preferredInspectorWidth, view.bounds.width - centerMinimumWidth - 1))
        inspectorSize?.priority = .init(999); inspectorSize?.isActive = true
        inspectorItem = item; horizontal.addSplitViewItem(item)
        controller.update()
    }
    private func hideInspector() {
        inspectorSize?.isActive = false; inspectorSize = nil
        inspector?.viewWillDisappear()
        if let item = inspectorItem { horizontal.removeSplitViewItem(item) }
        inspectorItem = nil; inspector = nil; inspectorDivider?.removeFromSuperview(); inspectorDivider = nil
    }
    private func showFiles(_ session: SSHSession) {
        guard filesItem == nil else { return }
        let controller = NSViewController(); controller.view = ToolPanelSurface()
        let item = NSSplitViewItem(viewController: controller); item.minimumThickness = 220
        filesSize = controller.view.heightAnchor.constraint(equalToConstant: min(preferredFilesHeight, view.bounds.height - preferredTerminalHeight - 1))
        filesSize?.priority = .init(999); filesSize?.isActive = true
        filesItem = item; vertical.addSplitViewItem(item); fileContainer = controller.view
        mountFiles(session, in: controller.view)
    }
    private func mountFiles(_ session: SSHSession, in host: NSView) {
        filesBrowser?.onDetach = nil; filesBrowser?.restoreWindow()
        host.subviews.forEach { $0.removeFromSuperview() }
        guard let browser = browserFor(session) else { return }
        filesBrowser = browser; filesSession = session.id
        browser.onRequestSeparateWindow = { [weak self, weak browser] in
            self?.wantsFiles = false; self?.hideFiles(); browser?.present()
        }
        browser.onRequestHide = { [weak self] in self?.wantsFiles = false; self?.hideFiles() }
        browser.embed(in: host, onDetach: { [weak self] in self?.wantsFiles = false; self?.hideFiles(restoring: false) })
    }
    private func hideFiles(restoring: Bool = true) {
        if restoring { filesBrowser?.onDetach = nil; filesBrowser?.restoreWindow() }
        filesBrowser?.onRequestHide = nil; filesBrowser?.onRequestSeparateWindow = nil
        filesBrowser = nil; filesSession = nil; fileContainer = nil
        filesSize?.isActive = false; filesSize = nil
        if let item = filesItem { vertical.removeSplitViewItem(item) }
        filesItem = nil; filesDivider?.removeFromSuperview(); filesDivider = nil
    }
    func refreshSession() { reconcile(); inspector?.update(); assistant?.refreshSession() }
    private func reconcile() {
        guard !adjusting, view.bounds.width > 0, view.bounds.height > 0 else { return }
        adjusting = true; defer { adjusting = false; workspace?.commandToolbar?.refresh() }
        connectionSidebar?.isCollapsed = !wantsSidebar || view.bounds.width < terminalMinimum.width + 241
        let resourcesFit = wantsInspector && contentAvailableWidth >= max(640, centerMinimumWidth + 281)
        let embedsAssistant = wantsAssistant && contentAvailableWidth >= centerMinimumWidth + 361 + (resourcesFit ? 281 : 0)
        let resourceReserve = resourcesFit ? min(preferredInspectorWidth, max(280, contentAvailableWidth - centerMinimumWidth - (embedsAssistant ? 362 : 1))) : 0
        let assistantWidth = embedsAssistant ? min(preferredAssistantWidth, contentAvailableWidth - centerMinimumWidth - resourceReserve - (resourcesFit ? 2 : 1)) : 0
        reconcileAssistant(embed: embedsAssistant, width: max(360, assistantWidth))
        if resourcesFit { showInspector() }
        else { hideInspector() }
        if wantsFiles, canEmbedFiles, let session = workspace?.selected, canShowFiles(session) {
            showFiles(session)
            if session.id != filesSession || !browserMatches(session), let host = fileContainer { mountFiles(session, in: host) }
        } else { hideFiles() }
        // Keep AppKit's hard window minimum small enough to reach the responsive breakpoints.
        // The preferred 18-row terminal and 600-point file view are enforced by reconciliation/dividers.
        horizontal.splitViewItems.first?.minimumThickness = terminalMinimum.width + (embedsAssistant ? 361 : 0)
        assistantSplit.splitViewItems.first?.minimumThickness = terminalMinimum.width
        vertical.splitViewItems.first?.minimumThickness = terminalMinimum.height
        if let inspectorSize { inspectorSize.constant = max(280, min(preferredInspectorWidth, contentAvailableWidth - centerMinimumWidth - assistantWidth - (embedsAssistant ? 2 : 1))) }
        if let filesSize { filesSize.constant = max(220, min(preferredFilesHeight, view.bounds.height - preferredTerminalHeight - 1)) }
        // Let the normal terminal/composer layout settle when no auxiliary panel is mounted.
        // Forcing that whole tree here can solve transient constraints during a draft resize.
        if inspectorItem != nil || filesItem != nil || assistantItem != nil { horizontal.view.layoutSubtreeIfNeeded() }
        layoutDividers()
    }
    func closePanels() {
        wantsFiles = false; wantsInspector = false; wantsAssistant = false
        assistant?.stop(); hideEmbeddedAssistant(); assistantWindow?.onClose = nil; assistantWindow?.close()
        hideFiles(); hideInspector(); inspectorWindow?.close()
    }
    @objc private func layoutDividers() {
        guard !layingOutDividers else { return }; layingOutDividers = true; defer { layingOutDividers = false }
        layoutDivider(in: horizontal.splitView, handle: &inspectorDivider, size: inspectorSize,
                      firstMinimum: centerMinimumWidth + (assistantItem == nil ? 0 : 361), secondMinimum: 280, secondMaximum: 480, kind: .resources)
        layoutDivider(in: assistantSplit.splitView, handle: &assistantDivider, size: assistantSize,
                      firstMinimum: centerMinimumWidth, secondMinimum: 360, secondMaximum: 720, kind: .assistant)
        layoutDivider(in: vertical.splitView, handle: &filesDivider, size: filesSize,
                      firstMinimum: preferredTerminalHeight, secondMinimum: 220, kind: .files)
    }
    private enum DividerKind { case resources, files, assistant }
    private func layoutDivider(in split: NSSplitView, handle: inout SplitDividerHandle?, size: NSLayoutConstraint?,
                               firstMinimum: CGFloat, secondMinimum: CGFloat, secondMaximum: CGFloat? = nil, kind: DividerKind) {
        guard split.arrangedSubviews.count == 2, let size else { return }
        let available = (split.isVertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
        let minimum = max(firstMinimum, secondMaximum.map { available - $0 } ?? firstMinimum)
        if handle == nil {
            split.arrangesAllSubviews = false
            let divider = SplitDividerHandle(split: split, firstMinimum: minimum, secondMinimum: secondMinimum)
            divider.identifier = .init(kind == .resources ? "Docklark.Panels.ResourcesDivider" : kind == .assistant ? "Docklark.Panels.AssistantDivider" : "Docklark.Panels.FilesDivider")
            divider.onMove = { [weak self, weak split, weak size] position in
                guard let self, let split, let size else { return }
                let space = (split.isVertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
                size.constant = space - position
                switch kind {
                case .resources: self.preferredInspectorWidth = size.constant; self.preferences.inspectorWidth = size.constant
                case .assistant: self.preferredAssistantWidth = size.constant; self.preferences.assistantWidth = size.constant
                case .files: self.preferredFilesHeight = size.constant; self.preferences.filesHeight = size.constant
                }
                split.layoutSubtreeIfNeeded()
            }
            split.addSubview(divider); handle = divider
        }
        guard let handle else { return }; handle.updateMinimums(first: minimum, second: secondMinimum)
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
    override func viewDidLayout() { super.viewDidLayout(); reconcile() }
}
