import AppKit
import SwiftTerm
import SessionCore

/// All menu actions remain bound to this terminal/session, never the most recently focused tab.
@MainActor
final class DocklarkTerminalView: TerminalView {
    var canPaste: () -> Bool = { false }
    var canUpload: () -> Bool = { false }
    var canReconnect: () -> Bool = { true }
    var canDisconnect: () -> Bool = { false }
    var canStartLocal: () -> Bool = { false }
    var onStartLocal: (() -> Void)?
    var onReconnect: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onUpload: (() -> Void)?
    var onFind: ((TerminalSearchAction) -> Void)?
    var onReset: (() -> Void)?
    var behaviorSettings = TerminalBehaviorSettings.shared
    private(set) var userIsOpeningLink = false
    var mappedKeyPresses = Set<UInt16>()
    var sessionLabel: () -> String = { L10n.text("common.current_session") }
    var inputTargetToken: () -> UUID? = { nil }
    var repeatCapacity: () -> Int = { TerminalArrowRepeat.maximumMultiplier }
    func resetConnectionState() {
        resetProtocolState()
        navigationKeyPresses.removeAll(); mappedKeyPresses.removeAll(); cancelMouseGestures()
        inputContext?.discardMarkedText(); unmarkText()
        appliedPalette = nil; applyTerminalAppearance()
        clearSearchHighlights(); onHistoryChanged?()
    }
    // Injectable for offline tests; production asks only for multiline paste.
    var approveMultilinePaste: ((String) -> Bool)?
    var onPasteText: ((String) -> Void)?
    var mousePresses: [Int: TerminalMousePress] = [:]
    var onContextMenu: ((NSEvent) -> Void)?
    var keyboardDefaults: UserDefaults = .standard
    var navigationKeyPresses: [UInt16: UInt32] = [:]
    var colorSettings = TerminalColorSettings.shared {
        didSet { oldValue.unregister(self); colorSettings.register(self); applyTerminalAppearance() }
    }
    private var updatingColorOverride = false
    var colorSchemeOverride: SessionCore.TerminalColorScheme? { didSet { if !updatingColorOverride { applyTerminalAppearance() } } }
    var paletteIDOverride: String? { didSet { if !updatingColorOverride { applyTerminalAppearance() } } }
    var temporaryPaletteID: String? { didSet { applyTerminalAppearance() } }
    private(set) var appliedPalette: TerminalPalette?
    private var workspaceBackgroundOpacity: CGFloat = 1
    var onAppearanceChanged: ((NSColor) -> Void)?
    var historySettings = TerminalHistorySettings.shared {
        didSet { oldValue.unregister(self); historySettings.register(self) }
    }
    var onHistoryChanged: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame, options: TerminalOptions(scrollback: TerminalHistorySettings.shared.lines, reflowCursorLine: false))
        verticalViewportAlignment = .bottomWhenFollowingOutput
        shiftAlwaysSelectsText = true
        colorSettings.register(self)
        TerminalTypographySettings.shared.register(self)
        historySettings.register(self)
        NotificationCenter.default.addObserver(self, selector: #selector(terminalColorsChanged), name: TerminalColorSettings.changed, object: nil)
        applyTerminalAppearance()
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    func applyHistoryLimit(_ lines: Int) {
        changeScrollback(lines); clearSearchHighlights(); onHistoryChanged?()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTerminalAppearance()
    }
    func applyTerminalAppearance() {
        setPrefersLightAlternateScreen(colorSettings.prefersLightFullScreenColors)
        let palette = colorSettings.resolved(id: temporaryPaletteID ?? paletteIDOverride, legacy: colorSchemeOverride,
            darkInterface: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        let previous = appliedPalette; appliedPalette = palette
        if let previous, TerminalPaletteAppearance.sameColors(previous, palette) { return }
        TerminalPaletteAppearance.apply(palette, to: self)
        applyBackgroundOpacity(workspaceBackgroundOpacity)
        onAppearanceChanged?(nativeBackgroundColor)
    }
    func applyBackgroundOpacity(_ alpha: CGFloat) {
        workspaceBackgroundOpacity = alpha
        // Do not reinstall the palette: doing so would discard remote OSC colors.
        if backgroundOpacity != alpha { backgroundOpacity = alpha }
    }
    func configureColors(id: String?, legacy: SessionCore.TerminalColorScheme?) {
        updatingColorOverride = true; paletteIDOverride = id; colorSchemeOverride = legacy; updatingColorOverride = false
        applyTerminalAppearance()
    }
    @objc private func terminalColorsChanged() { applyTerminalAppearance() }
    override func mouseDown(with event: NSEvent) {
        routeMouseDown(event)
    }
    override func mouseUp(with event: NSEvent) {
        routeMouseContinuation(event, release: true)
    }
    override func mouseDragged(with event: NSEvent) { routeMouseContinuation(event, release: false) }
    /// Called only after a user selection gesture, never by remote output or search highlights.
    func copyUserSelection() {
        guard let text = getSelection(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    override func copy(_ sender: Any) { copyUserSelection() }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { routeMouseDown(event) } else { super.otherMouseDown(with: event) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { routeMouseContinuation(event, release: true) } else { super.otherMouseUp(with: event) }
    }
    override func otherMouseDragged(with event: NSEvent) {
        if event.buttonNumber == 2 { routeMouseContinuation(event, release: false) } else { super.otherMouseDragged(with: event) }
    }
    override func rightMouseDown(with event: NSEvent) { routeMouseDown(event) }
    override func rightMouseUp(with event: NSEvent) { routeMouseContinuation(event, release: true) }
    override func rightMouseDragged(with event: NSEvent) { routeMouseContinuation(event, release: false) }
    func forwardMouseEvent(_ event: NSEvent) {
        userIsOpeningLink = event.type == .leftMouseUp && event.modifierFlags.contains(.command)
        defer { userIsOpeningLink = false }
        switch event.type {
        case .leftMouseDown: super.mouseDown(with: event)
        case .leftMouseUp: super.mouseUp(with: event)
        case .leftMouseDragged: super.mouseDragged(with: event)
        case .rightMouseDown: super.rightMouseDown(with: event)
        case .rightMouseUp: super.rightMouseUp(with: event)
        case .rightMouseDragged: super.rightMouseDragged(with: event)
        case .otherMouseDown: super.otherMouseDown(with: event)
        case .otherMouseUp: super.otherMouseUp(with: event)
        case .otherMouseDragged: super.otherMouseDragged(with: event)
        default: break
        }
    }
    func showContextMenu(_ event: NSEvent) {
        window?.makeFirstResponder(self)
        if let onContextMenu { onContextMenu(event); return }
        NSMenu.popUpContextMenu(makeContextMenu(), with: event, for: self)
    }
    func makeContextMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.text("docklark_terminal_view.terminal")); menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector, _ enabled: Bool, key: String = "") {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            entry.target = self; entry.isEnabled = enabled
            if !key.isEmpty { entry.keyEquivalentModifierMask = [.control, .shift] }
        }
        item(L10n.text("common.reconnect"), #selector(reconnectAction), canReconnect(), key: "r")
        item(L10n.text("docklark_terminal_view.disconnect"), #selector(disconnectAction), canDisconnect())
        if canStartLocal() { item(L10n.text("docklark_terminal_view.retry_local_shell"), #selector(startLocalAction), true) }
        menu.addItem(.separator())
        item(L10n.text("common.copy"), #selector(copy(_:)), !(getSelection() ?? "").isEmpty, key: "c")
        item(L10n.text("common.paste"), #selector(paste(_:)), canPasteFromClipboard, key: "v")
        item(L10n.text("common.select_all"), #selector(selectAllAction), true)
        item(L10n.text("docklark_terminal_view.clear_selection"), #selector(clearSelectionAction), selectionActive)
        if let text = getSelection(), !text.isEmpty, let workspace = window?.windowController as? SessionWindowController,
           let session = workspace.sessions.first(where: { $0.terminal === self }) {
            let target = AITerminalTarget(workspaceID: workspace.workspaceID, sessionID: session.id, generation: session.inputGeneration,
                                          endpoint: session.state == .local ? "local:macOS" : session.monitoringEndpointLabel,
                                          routeGeneration: session.monitoringGeneration)
            menu.addItem(ActionMenuItem(toolText("添加到 AI 助手…", "Ask AI about selection…")) { [weak workspace] in
                workspace?.toolPanels?.showAssistant(selection: text, target: target)
            })
        }
        menu.addItem(.separator())
        item(L10n.text("common.find"), #selector(findAction), true, key: "f")
        item(L10n.text("terminal_improvements.reset"), #selector(resetAction), true)
        item(L10n.text("docklark_terminal_view.upload_files_to_current_directory"), #selector(uploadAction), canUpload())
        menu.addItem(.separator()); menu.addItem(makeKeyboardMenu())
        let behavior = NSMenuItem(title: L10n.text("terminal_improvements.behavior"), action: nil, keyEquivalent: "")
        behavior.submenu = behaviorSettings.menu(); menu.addItem(behavior)
        return menu
    }
    override func paste(_ sender: Any) {
        guard canPaste(), let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        let ticket = inputTargetToken()
        do {
            if try TerminalPastePolicy.needsConfirmation(text) {
                let permitted = approveMultilinePaste?(text) ?? TerminalPasteConfirmation.confirm(text, sessionLabel: sessionLabel())
                guard permitted else { return }
            }
            guard canPaste(), inputTargetToken() == ticket else { return }
            window?.makeFirstResponder(self)
            if let onPasteText { onPasteText(text) } else { pasteText(text) }
        } catch { message(L10n.text("docklark_terminal_view.text_not_pasted"), error.localizedDescription) }
    }
    func handleShortcut(_ event: NSEvent, fromKeyWindow: Bool) -> Bool {
        guard fromKeyWindow, event.type == .keyDown, let window, window.firstResponder === self else {
            return false
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = shortcutCharacter(event)
        if flags == [.command, .option], key == "o" {
            let enabled = !(keyboardDefaults.object(forKey: "Docklark.Keyboard.leftOption") as? Bool ?? true)
            keyboardDefaults.set(enabled, forKey: "Docklark.Keyboard.leftOption")
            keyboardDefaults.set(enabled, forKey: "Docklark.Keyboard.rightOption")
            optionAsMetaKey = enabled; return true
        }
        if flags == [.control, .shift] {
            switch key {
            case "c": copy(self)
            case "v": paste(self)
            case "f": findAction()
            case "r": reconnectAction()
            default: return routeTerminalKey(event)
            }
            return true
        }
        if flags == .command, key == "f" { onFind?(.present(.inline)); return true }
        if routeTerminalKey(event) { return true }
        return false
    }
    private func shortcutCharacter(_ event: NSEvent) -> String? {
        if event.modifierFlags.contains(.control), let text = event.characters, text.unicodeScalars.count == 1,
           let scalar = text.unicodeScalars.first, (1...26).contains(scalar.value) {
            return String(UnicodeScalar(scalar.value + 96)!)
        }
        let value = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers
        if let value, value.unicodeScalars.count == 1, let scalar = value.unicodeScalars.first,
           (1...26).contains(scalar.value) { return String(UnicodeScalar(scalar.value + 96)!) }
        return value?.lowercased()
    }
    /// Handle terminal keys before AppKit's text bindings can turn Home/End into
    /// scrolling or Ctrl-C into cancelOperation (Escape). Never synthesize Return.
    private func routeTerminalKey(_ event: NSEvent) -> Bool {
        if TerminalInterruptRouting.isControlC(event) {
            _ = forwardInterruptKeyDown(event, origin: .terminal)
            return true
        }
        return routePhysicalTerminalKey(event)
    }
    /// Both the terminal and the empty composer use this one encoder. False means
    /// consumed but not forwarded (busy, stale target, or key auto-repeat).
    @discardableResult
    func forwardInterruptKeyDown(_ event: NSEvent, origin: TerminalInterruptOrigin) -> Bool {
        guard TerminalInterruptRouting.isControlC(event), !event.isARepeat else { return false }
        let ticket = inputTargetToken()
        inputContext?.discardMarkedText(); unmarkText(); selectNone()
        guard inputTargetToken() == ticket else { return false }
        if let receiver = terminalDelegate as? any TerminalInterruptReceiver {
            return receiver.forwardInterrupt(origin: origin) { self.encodeInterrupt(event) }
        }
        encodeInterrupt(event)
        return true
    }
    private func encodeInterrupt(_ event: NSEvent) {
        if keyboardEnhancementFlags.isEmpty { send([3]) }
        else { super.keyDown(with: event) }
    }
    private var canPasteFromClipboard: Bool {
        canPaste() && NSPasteboard.general.availableType(from: [.string]) != nil
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) { return canPasteFromClipboard }
        return super.validateUserInterfaceItem(item)
    }
    @objc private func reconnectAction() { if canReconnect() { onReconnect?() } }
    @objc private func disconnectAction() { if canDisconnect() { onDisconnect?() } }
    @objc private func startLocalAction() { if canStartLocal() { onStartLocal?() } }
    @objc private func uploadAction() { if canUpload() { onUpload?() } }
    @objc private func findAction() { onFind?(.present(.detached)) }
    override func performFindPanelAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        switch item.tag {
        case Int(NSFindPanelAction.showFindPanel.rawValue): onFind?(.present(.inline))
        case Int(NSFindPanelAction.next.rawValue): onFind?(.next)
        case Int(NSFindPanelAction.previous.rawValue): onFind?(.previous)
        case Int(NSFindPanelAction.setFindString.rawValue): onFind?(.useSelection)
        default: break
        }
    }
    override func performTextFinderAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let action = NSTextFinder.Action(rawValue: item.tag) else { return }
        switch action {
        case .showFindInterface: onFind?(.present(.inline))
        case .hideFindInterface: onFind?(.close)
        case .nextMatch: onFind?(.next)
        case .previousMatch: onFind?(.previous)
        case .setSearchString: onFind?(.useSelection)
        default: break
        }
    }
    @objc private func resetAction() { onReset?() }
    @objc private func selectAllAction() { selectAll(); copyUserSelection() }
    @objc private func clearSelectionAction() { selectNone() }
}

/// SwiftTerm deliberately keeps performKeyEquivalent non-open. Intercept at the owning
/// NSWindow instead of patching/swizzling the dependency or installing global key hooks.
@MainActor
final class DocklarkWindow: NSWindow {
    private let arrowKeys = TerminalArrowKeyRouting()
    private let tabKeys = WorkspaceTabKeyRouting()
    private var interruptPresses: [UInt16: TerminalInterruptPress] = [:]
    private var navigationPresses: [UInt16: TerminalInterruptPress] = [:]
    func hasInterruptPress(_ keyCode: UInt16) -> Bool { interruptPresses[keyCode] != nil }
    func hasNavigationPress(_ keyCode: UInt16) -> Bool { navigationPresses[keyCode] != nil }
    func hasArrowPress(_ keyCode: UInt16) -> Bool { arrowKeys.owns(keyCode) }
    func hasTabSwitchPress(_ keyCode: UInt16) -> Bool { tabKeys.owns(keyCode) }
    func cancelArrowKeys(for terminal: DocklarkTerminalView? = nil) { arrowKeys.invalidate(for: terminal) }
    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let previous = firstResponder
        let changed = super.makeFirstResponder(responder)
        if changed, previous !== firstResponder {
            (previous as? DocklarkTerminalView)?.cancelMouseGestures()
            arrowKeys.invalidate()
        }
        if changed { HorizontalOverflowView.reveal(firstResponder) }
        return changed
    }
    override func resignKey() {
        arrowKeys.invalidate()
        tabKeys.invalidate()
        (firstResponder as? DocklarkTerminalView)?.cancelMouseGestures()
        interruptPresses.removeAll()
        for (code, press) in navigationPresses { press.terminal?.navigationKeyPresses.removeValue(forKey: code) }
        navigationPresses.removeAll()
        super.resignKey()
    }
    override func close() {
        arrowKeys.invalidate()
        tabKeys.reset()
        super.close()
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .flagsChanged { arrowKeys.resetAcceleration() }
        if event.type == .keyDown, routeShortcut(event, isKeyWindow: isKeyWindow) { return }
        if event.type == .keyUp, routeKeyRelease(event, isKeyWindow: isKeyWindow) { return }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type),
           let root = contentView {
            var hit = root.hitTest(root.convert(event.locationInWindow, from: nil))
            while let view = hit {
                if let pane = (view as? SessionPaneView)?.controller {
                    pane.workspace?.activatePane(pane.id); break
                }
                hit = view.superview
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if routeShortcut(event, isKeyWindow: isKeyWindow) { return true }
        return super.performKeyEquivalent(with: event)
    }
    func routeKeyRelease(_ event: NSEvent, isKeyWindow: Bool) -> Bool {
        guard event.type == .keyUp else { return false }
        if tabKeys.keyUp(event) { return true }
        if arrowKeys.keyUp(event, in: self, isKeyWindow: isKeyWindow) { return true }
        if let press = navigationPresses.removeValue(forKey: event.keyCode) {
            if isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil,
               let terminal = press.terminal, terminal.window === self,
               terminal.inputTargetToken() == press.generation {
                _ = terminal.routePhysicalTerminalKey(event)
            } else { press.terminal?.navigationKeyPresses.removeValue(forKey: event.keyCode) }
            return true
        }
        if let press = interruptPresses.removeValue(forKey: event.keyCode) {
            if press.interruptWasForwarded, isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil,
               let terminal = press.terminal, terminal.window === self,
               terminal.inputTargetToken() == press.generation,
               let release = TerminalInterruptRouting.controlCEvent(from: event) {
                // Kitty release belongs to the original press, never a newly selected tab.
                terminal.keyUp(with: release)
            }
            return true
        }
        guard isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil,
              let terminal = firstResponder as? DocklarkTerminalView else { return false }
        return terminal.routePhysicalTerminalKey(event)
    }
    /// The OS supplies isKeyWindow in production. Explicit state makes positive and negative
    /// routing branches testable without requesting focus from a headless CI WindowServer.
    func routeShortcut(_ event: NSEvent, isKeyWindow: Bool) -> Bool {
        if tabKeys.keyDown(event, in: self, isKeyWindow: isKeyWindow) { return true }
        // Menu tracking keeps the terminal as first responder. Its navigation
        // keys belong to AppKit until the menu closes, not to the remote shell.
        guard RunLoop.current.currentMode != .eventTracking else { arrowKeys.invalidate(); return false }
        if arrowKeys.keyDown(event, in: self, isKeyWindow: isKeyWindow) { return true }
        guard isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        if (windowController as? SessionWindowController)?.searchController?.routeShortcut(event, in: self) == true { return true }
        let controlC = TerminalInterruptRouting.isControlC(event)
        let commandC = TerminalInterruptRouting.isCommandC(event)
        if controlC || commandC {
            let target: DocklarkTerminalView?
            let origin: TerminalInterruptOrigin
            if let terminal = firstResponder as? DocklarkTerminalView {
                // Decide before AppKit's Copy menu and before clearing selection.
                if commandC, !(terminal.getSelection() ?? "").isEmpty {
                    if !event.isARepeat { terminal.copy(terminal) }
                    return true
                }
                target = terminal; origin = .terminal
            } else if controlC, let composer = firstResponder as? CommandComposerView, composer.canForwardInterrupt,
                      let workspace = windowController as? SessionWindowController, composer === workspace.commandController.composer {
                // Deliberately ignore the command broadcast scope.
                target = workspace.selected?.terminal; origin = .composer
            } else { return false }
            guard let target, target.window === self else { return false }
            guard !event.isARepeat, interruptPresses[event.keyCode] == nil,
                  let interrupt = TerminalInterruptRouting.controlCEvent(from: event) else { return true }
            // Record before dispatch: cancellation may open a modal dialog and
            // reenter event handling. One physical press must not dispatch twice.
            let press = TerminalInterruptPress(terminal: target, generation: target.inputTargetToken())
            interruptPresses[event.keyCode] = press
            press.interruptWasForwarded = target.forwardInterruptKeyDown(interrupt, origin: origin)
            return true
        }
        guard let terminal = firstResponder as? DocklarkTerminalView else { return false }
        let handled = terminal.handleShortcut(event, fromKeyWindow: isKeyWindow)
        if handled, terminal.navigationKeyPresses[event.keyCode] != nil {
            navigationPresses[event.keyCode] = TerminalInterruptPress(terminal: terminal, generation: terminal.inputTargetToken())
        }
        return handled
    }
}
