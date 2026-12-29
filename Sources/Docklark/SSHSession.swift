import AppKit
import Darwin
import SessionCore
import SwiftTerm
import CSafeFiles
import OSLog

/// A stable tab owns its local/remote PTYs, terminal and FIFO writer. Never route by focus.
@MainActor
final class SSHSession: NSObject, TerminalViewDelegate {
    static let lifecycleChanged = Notification.Name("Docklark.SSHSessionLifecycleChanged")
    static let codexControlChanged = Notification.Name("Docklark.CodexControlChanged")
    private(set) var codexLease: CodexControlLease?
    let id = UUID()
    let tabAppearance = WorkspaceTabAppearance()
    private(set) var profile: ConnectionProfile
    private(set) var configuration: SSHLaunchConfiguration
    let terminal = DocklarkTerminalView(frame: NSRect(x: 0, y: 0, width: 1100, height: 650))
    let view = FileDropView(frame: NSRect(x: 0, y: 0, width: 1100, height: 650))
    weak var ownerWindow: NSWindow?
    private var tabName: SessionTabTitle
    var isLocked = false
    private(set) var isAuxiliaryTool = false
    private weak var auxiliarySource: SSHSession?
    private var auxiliaryTarget: RemoteMonitorTarget?
    private var auxiliaryCommand: String?
    private var auxiliaryBootstrap: SSHAssetBootstrap?
    private var auxiliaryOutputRoute = TerminalTargetRoute()
    private var auxiliaryBootstrapStarted = Date()
    func configureAuxiliary(source: SSHSession, target: RemoteMonitorTarget, command: String) {
        isAuxiliaryTool = true; auxiliarySource = source; auxiliaryTarget = target; auxiliaryCommand = command
    }
    var terminalTitle: String { tabName.terminalTitle }
    var displayName: String {
        get { tabName.displayName }
        set { tabName.customName = newValue; onChanged?() }
    }
    func tabTitle(showTerminalTitle: Bool) -> String {
        tabName.title(showTerminalTitle: showTerminalTitle)
    }
    var monitoringEndpointLabel: String {
        if terminalTarget.blocked { return toolText("当前目标待确认", "Current target unverified") }
        if terminalTarget.isMenu { return toolText("堡垒机菜单 · ", "Bastion menu · ") + entryEndpointLabel }
        if let nested = terminalTarget.nestedHops.last { return nested.label + toolText(" · 经 ", " · via ") + entryEndpointLabel }
        return terminalTarget.asset.map { $0.label + toolText(" · 经 ", " · via ") + entryEndpointLabel } ?? entryEndpointLabel
    }
    var entryEndpointLabel: String { lastManualInvocation?.endpoint ?? configuration.endpointLabel }
    private var terminalTarget = TerminalTargetRoute()
    private var targetEpoch: UUID?
    private var terminalInputLine = Data()
    private var terminalInputEdited = false
    var monitoringGeneration: UUID { targetEpoch ?? inputGeneration }
    var reconnectTargetLabel: String { lastManualInvocation?.endpoint ?? "\(profile.name) · \(configuration.endpointLabel)" }
    func makeDuplicate() throws -> SSHSession {
        rememberLocalDirectory()
        let copy = try SSHSession(profile: profile, helperExecutable: helperExecutable,
                                  environment: environmentOverride, colors: terminal.colorSettings,
                                  passwords: passwords, preparePasswordAccess: preparePasswordAccess)
        if isAuxiliaryTool {
            guard let source = auxiliarySource, let target = auxiliaryTarget, let command = auxiliaryCommand,
                  source.monitoringGeneration == target.generation, source.state == .connected else { throw ResourceMonitorError.invalidTarget }
            copy.configureAuxiliary(source: source, target: target, command: command)
        }
        copy.lastManualInvocation = lastManualInvocation; copy.localDirectory = localDirectory
        copy.tabName = tabName
        copy.tabAppearance.colorOverride = tabAppearance.colorOverride
        copy.terminal.font = terminal.font
        copy.terminal.temporaryPaletteID = terminal.temporaryPaletteID
        return copy
    }
    private var localProcess: SessionProcess?
    private var remoteProcess: SessionProcess?
    private var process: LocalProcess? { state == .local ? localProcess?.child : remoteProcess?.child }
    private var bridge: SessionBridge?
    private var bridgeClient: Int32?
    private(set) var connectionChannel: SSHConnectionChannel?
    private var multiplexingSocketPath: String?
    private var multiplexingDirectory: SSHMultiplexingDirectory?
    private var channelPreparationError: String?
    private let helperExecutable: String
    private let environmentOverride: [String: String]?
    private var localDirectory = FileManager.default.homeDirectoryForCurrentUser.path
    private enum StopIntent { case returnLocal, reconnect, close }
    private var stopIntent: StopIntent = .returnLocal
    private(set) var lastManualInvocation: ManualSSHInvocation?
    private(set) var state: TerminalSessionState = .idle
    private(set) var inputGeneration = UUID()
    private(set) var endpointLabel: String
    let preferences: TerminalBehaviorSettings
    private var oscObservation: TerminalOscObservation?
    private(set) var shellIntegration = ShellIntegrationState()
    private var aiCommand: AITerminalOperation?
    var isAIExecuting: Bool { aiCommand != nil }
    private var acceptsAIInput: Bool { aiCommand?.allowsInteractiveInput == true && aiCommand?.capture.hasStarted == true }
    private(set) var hasPendingTerminalInput = false
    private var lastBell = -TimeInterval.infinity
    private var clipboardPromptActive = false
    private var lastClipboardRead = -TimeInterval.infinity
    var approveLink: ((URL) -> Bool)?
    var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var approveClipboardRead: (() -> Bool)?
    var broadcastSources: [UUID: () -> Void] = [:] { didSet { updateBroadcastIndicator() } }
    var broadcastSourceNames: [UUID: String] = [:]
    private let broadcastButton = NSButton(title: "", target: nil, action: nil)
    private var askPassContext: SSHAskPassContext?
    private let passwords: any PasswordVault
    private let preparePasswordAccess: ((String) async throws -> Bool)?
    private var credentialPreparation: Task<Void, Never>?
    private var transfer = ZModemTransfer()
    private static let transferLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Docklark", category: "ZMODEM")
    private(set) var transferDiagnostics: [ZTransferDiagnostic] = []
    private var timer: Timer?
    private struct QueuedInput {
        var bytes: ArraySlice<UInt8>
        let lease: UUID?
        let aiOperation: UUID?
    }
    private var outgoing: [QueuedInput] = []
    private var codexWriteRetry: Task<Void, Never>?
    private var queuedBytes = 0
    private var writing = false
    private var generation = UUID()
    private var disconnecting = false
    private var chooser: NSOpenPanel?
    private var destination: URL?
    private var lastProgressUpdate: TimeInterval = 0
    private(set) var transferState = TransferPresentation()
    private(set) var transferWindow: TransferWindowController?
    var approveTransferCancellation: (() -> Bool)?
    var isRunning: Bool { localProcess != nil || remoteProcess != nil }
    private(set) var statusText = L10n.text("common.not_connected")
    var transferText: String { transferState.message + (transferState.notice.map { " · " + $0 } ?? "") }
    var transferFraction: Double { transferState.fraction }
    var onChanged: (() -> Void)?
    var onOutputChanged: (() -> Void)?
    var workbench: WorkbenchSessionController?
    var routeCatalogProvider: (() -> Catalog)?
    private var jumpRoute: SSHJumpRouteController?
    private var jumpPreparation: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var connectedSince: TimeInterval?
    private var retryDiagnostics = ""
    private var automaticReconnectEnabled: Bool {
        if let catalog = routeCatalogProvider?() {
            guard let saved = catalog.connections.first(where: { $0.id == profile.id }), saved.host == configuration.host,
                  saved.port == configuration.port, saved.username == configuration.username else { return false }
            return saved.workbench?.autoReconnect == true
        }
        return profile.workbench?.autoReconnect == true
    }
    lazy var activity = SessionActivityController(generation: inputGeneration)
    var statusPresentation: SessionStatusPresentation {
        let size = terminal.terminalDimensions
        return SessionStatusPresentation(state: state, columns: size.cols, rows: size.rows)
    }
    var onFinished: (() -> Void)?
    var isTransferring: Bool { state.isRemote && !disconnecting && transfer.isBusy && !transfer.hasFailed }
    var canAcceptInput: Bool { state.acceptsInput && process != nil && !disconnecting && auxiliaryBootstrap == nil && (!state.isRemote || !transfer.isBusy) }
    var canSendCommands: Bool { canAcceptInput && !isAIExecuting && (state == .connected || state == .local) }
    var canAcceptCodexInput: Bool { canSendCommands }

    func startCodexControl(_ lease: CodexControlLease) {
        codexLease = lease
        NotificationCenter.default.post(name: Self.codexControlChanged, object: self)
    }
    func endCodexControl(resumeWriter: Bool = true) {
        guard let lease = codexLease else { return }
        codexLease = nil
        codexWriteRetry?.cancel(); codexWriteRetry = nil
        for index in outgoing.indices.reversed() where outgoing[index].lease == lease.id {
            queuedBytes -= outgoing.remove(at: index).bytes.count
        }
        NotificationCenter.default.post(name: Self.codexControlChanged, object: self)
        if resumeWriter { pumpWriter() }
    }
    func writeCodexInput(_ bytes: [UInt8], lease: CodexControlLease) -> Bool {
        guard codexLease === lease, inputGeneration == lease.generation, canAcceptCodexInput,
              !bytes.isEmpty, queuedBytes + bytes.count <= 128 * 1024 else { return false }
        return enqueue(bytes, owner: lease.id) && codexLease === lease
    }
    var canUpload: Bool { !isAuxiliaryTool && state == .connected && canAcceptInput && !isAIExecuting }
    var canDisconnect: Bool { state.isRemote && !disconnecting }
    var isClosing: Bool { state == .switching || state == .closing }

    /// SFTP retains the saved entry. Resource tools use a separately versioned,
    /// verified route to the terminal's currently selected asset.
    var resourceMonitorTarget: RemoteMonitorTarget? {
        guard canOpenSFTP, !terminalTarget.isMenu, !terminalTarget.blocked,
              let entry = try? prepareConnectionChannel().target else { return nil }
        guard targetEpoch != nil else { return entry }
        guard var target = try? RemoteMonitorTarget(generation: monitoringGeneration, socketPath: entry.socketPath,
                                                    host: entry.host, port: entry.port, username: entry.username) else { return nil }
        target.interactiveAsset = terminalTarget.asset
        target.nestedHops = terminalTarget.nestedHops
        return target
    }
    // A connected entry stays actionable so that a missing channel produces a useful explanation.
    var canOpenSFTP: Bool { !isAuxiliaryTool && state == .connected && !disconnecting }
    var auxiliaryUnavailableReason: String? {
        if isAuxiliaryTool { return toolText("容器终端的资源与文件管理请使用原 SSH 会话。", "Use the source SSH session for container host resources and files.") }
        if state == .connecting { return L10n.text("ssh_session.waiting_for_ssh_authentication") }
        if state == .local { return L10n.text("ssh_session.local_shell_establish_an_ssh_connection_first") }
        guard state == .connected, !disconnecting else { return L10n.text("common.connect_to_monitor_linux_macos_resources") }
        if terminalTarget.isMenu { return toolText("请在堡垒机菜单选择目标机器；未采集入口数据。", "Select an asset in the bastion menu; entry data is not collected.") }
        if terminalTarget.blocked { return toolText("终端目标正在变化或尚未核实；已停止采集和远端操作，避免使用上一台机器的数据。", "Terminal target is changing or unverified; collection and remote operations stopped.") }
        if resourceMonitorTarget != nil { return nil }
        return channelPreparationError ?? L10n.text("ssh_session.the_dedicated_ssh_channel_is_not_ready_reconnect_this")
    }

    /// Lazily resolve the authenticated entry, not a remote channel or monitor UI state.
    /// A failed attempt is retryable; it never disables the main connection's control socket.
    func prepareConnectionChannel() throws -> SSHConnectionChannel {
        guard canOpenSFTP else { throw ConfigurationError(L10n.text("ssh_session.complete_ssh_login_in_this_tab_first")) }
        if let channel = connectionChannel, channel.target.generation == inputGeneration { return channel }
        do {
            guard let socketPath = multiplexingSocketPath else {
                throw ConfigurationError(channelPreparationError ?? L10n.text("ssh_session.local_ssh_multiplexing_is_not_ready_reconnect_this_tab"))
            }
            let host: String, username: String, port: Int
            if let invocation = lastManualInvocation {
                guard let resolvedHost = invocation.resolvedHost, let resolvedPort = invocation.resolvedPort,
                      let resolvedUsername = invocation.resolvedUsername else {
                    throw ConfigurationError(L10n.text("ssh_session.the_manual_ssh_connection_did_not_provide_resolved_endpoint"))
                }
                host = resolvedHost; port = resolvedPort; username = resolvedUsername
            } else {
                host = configuration.host; port = configuration.port; username = configuration.username
            }
            let channel = try SSHConnectionChannel(generation: inputGeneration, socketPath: socketPath,
                                                   host: host, port: port, username: username)
            connectionChannel = channel; channelPreparationError = nil
            return channel
        } catch {
            channelPreparationError = error.localizedDescription
            throw error
        }
    }

    init(profile: ConnectionProfile, helperExecutable: String? = nil, environment: [String: String]? = nil,
         colors: TerminalColorSettings = .shared, preferences: TerminalBehaviorSettings = .shared,
         passwords: any PasswordVault = LocalPasswords.shared,
         preparePasswordAccess: ((String) async throws -> Bool)? = nil) throws {
        let configuration = try profile.configuration()
        self.profile = profile; self.configuration = configuration
        tabName = SessionTabTitle(name: profile.name, target: .init(configuration: configuration))
        endpointLabel = configuration.endpointLabel
        self.helperExecutable = helperExecutable ?? Bundle.main.executableURL!.path
        environmentOverride = environment
        self.preferences = preferences
        self.passwords = passwords; self.preparePasswordAccess = preparePasswordAccess
        localDirectory = environment?["HOME"] ?? NSHomeDirectory()
        super.init()
        terminal.colorSettings = colors
        terminal.configureColors(id: profile.terminalPaletteID, legacy: profile.terminalColorScheme)
        tabAppearance.connectionColor = profile.tabColorRGB
        view.wantsLayer = true; view.layer?.backgroundColor = NSColor.clear.cgColor
        terminal.onAppearanceChanged = { [weak self] _ in self?.onChanged?() }
        terminal.terminalDelegate = self
        terminal.onHistoryChanged = { [weak self] in self?.onOutputChanged?() }
        terminal.notifyUpdateChanges = true
        terminal.canPaste = { [weak self] in self?.canAcceptInput == true && (self?.isAIExecuting == false || self?.acceptsAIInput == true) }
        terminal.canUpload = { [weak self] in self?.canUpload == true }
        terminal.canReconnect = { [weak self] in self?.isClosing == false }
        terminal.canDisconnect = { [weak self] in self?.canDisconnect == true }
        terminal.canStartLocal = { [weak self] in self?.state == .localFailed || self?.state == .disconnected }
        terminal.onStartLocal = { [weak self] in self?.startLocalShell() }
        terminal.sessionLabel = { [weak self] in self?.displayName ?? L10n.text("common.current_session") }
        terminal.inputTargetToken = { [weak self] in self?.inputGeneration }
        terminal.repeatCapacity = { [weak self] in
            guard let self, self.canAcceptInput else { return 0 }
            // Pause repeats before the FIFO's hard limit. Never catch up later.
            return max(0, min(TerminalArrowRepeat.maximumMultiplier, (16 * 1024 - self.queuedBytes) / 64))
        }
        terminal.onReset = { [weak self] in self?.resetTerminal() }
        terminal.behaviorSettings = preferences
        terminal.onUpload = { [weak self] in self?.requestUpload() }
        terminal.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        terminal.unregisterDraggedTypes()
        terminal.frame = view.bounds; terminal.autoresizingMask = [.width, .height]
        view.addSubview(terminal)
        view.onFiles = { [weak self] urls in self?.handleDroppedFiles(urls) }
        broadcastButton.target = self; broadcastButton.action = #selector(stopBroadcast)
        broadcastButton.bezelStyle = .rounded; broadcastButton.contentTintColor = .systemOrange
        broadcastButton.translatesAutoresizingMaskIntoConstraints = false; broadcastButton.isHidden = true
        view.addSubview(broadcastButton)
        NSLayoutConstraint.activate([broadcastButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
                                     broadcastButton.topAnchor.constraint(equalTo: view.topAnchor, constant: 5)])
        configureTransfer()
    }
    private func configureTransfer() {
        transfer = ZModemTransfer()
        let ticket = inputGeneration
        transfer.onTerminal = { [weak self] bytes in
            guard let self, self.inputGeneration == ticket, !self.disconnecting else { return }
            self.feed(bytes)
        }
        transfer.onWire = { [weak self] bytes in
            guard let self, self.inputGeneration == ticket else { return }; self.enqueue(bytes)
        }
        transfer.onEvent = { [weak self] event in
            guard let self, self.inputGeneration == ticket else { return }; self.handleTransfer(event)
        }
        transfer.onDiagnostic = { [weak self] diagnostic in
            guard let self, self.inputGeneration == ticket else { return }
            self.transferDiagnostics.append(diagnostic)
            if self.transferDiagnostics.count > 64 { self.transferDiagnostics.removeFirst() }
            // Structured metadata only. Never enable LocalProcess's raw byte logging.
            Self.transferLogger.notice("\(diagnostic.summary, privacy: .public)")
            // Record at the source: a CRC error, recovery and failure can all
            // happen between presentation snapshots in the same PTY callback.
            RuntimeLog.shared.record(diagnostic.failureCode != nil ? .error : (diagnostic.retry > 0 ? .warning : .info),
                "zmodem", "protocol_diagnostic", fields: diagnostic.fields.merging([
                    "tab": self.id.uuidString, "generation": ticket.uuidString
                ]) { _, new in new })
        }
    }
    private func feed(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        if state == .connected, !isAuxiliaryTool {
            let revision = terminalTarget.revision
            terminalTarget.consume(Data(bytes))
            if revision != terminalTarget.revision { targetContextChanged() }
        }
        var visible = bytes
        if let operation = aiCommand, operation.generation == inputGeneration {
            let started = operation.capture.hasStarted
            visible = Array(operation.capture.consume(Data(bytes)))
            if !started, operation.capture.hasStarted {
                let source = operation.displayCommand.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
                terminal.feed(byteArray: Array(source.utf8)[...])
            }
            if let result = operation.capture.result {
                aiCommand = nil; operation.finish(.success(result)); onChanged?()
            }
        }
        if !visible.isEmpty { terminal.feed(byteArray: visible[...]); codexLease?.record(visible) }; onOutputChanged?()
        workbench?.consume(bytes)
        activity.recordOutput(generation: inputGeneration)
    }
    #if DEBUG
    /// Only separately stamped offline preview bundles can inject sample terminal output.
    func receivePreviewOutput(_ text: String) {
        guard Bundle.main.object(forInfoDictionaryKey: "DocklarkOfflinePreview") as? Bool == true,
              !isRunning, state != .closed, !text.isEmpty else { return }
        activity.recordReceived(generation: inputGeneration); feed(Array(text.utf8))
    }
    #endif
    private func transition(_ next: TerminalSessionState, _ text: String, newTarget: Bool = false) {
        if newTarget {
            endCodexControl(resumeWriter: false)
            let previousTarget = monitoringGeneration
            state = next
            terminalTarget = TerminalTargetRoute(); targetEpoch = UUID()
            InteractiveAssetChannel.invalidate(previousTarget)
            cancelAICommand(error: AIError.toolDenied("连接已变化，终端执行结果未确认。"), interrupt: false)
            (terminal.window as? DocklarkWindow)?.cancelArrowKeys(for: terminal)
            inputGeneration = UUID(); targetEpoch = nil; clearWriter()
            hasPendingTerminalInput = false
            terminalInputLine = Data(); terminalInputEdited = false
            activity.resetTransport(generation: inputGeneration)
            oscObservation?.cancel(); shellIntegration = ShellIntegrationState()
            terminal.resetConnectionState()
            observeShellEvents()
        }
        state = next; disconnecting = next == .switching || next == .closing
        if next == .connected { connectedSince = ProcessInfo.processInfo.systemUptime }
        workbench?.lifecycleChanged()
        NotificationCenter.default.post(name: Self.lifecycleChanged, object: self)
        updateStatus(text)
    }
    private func clearWriter() {
        codexWriteRetry?.cancel(); codexWriteRetry = nil
        generation = UUID(); outgoing = []; queuedBytes = 0; writing = false
    }
    private func environment() -> [String: String] {
        var result = environmentOverride ?? ProcessInfo.processInfo.environment
        for key in Array(result.keys) where key.hasPrefix("DOCKLARK_") || key.hasPrefix("SSH_ASKPASS") { result.removeValue(forKey: key) }
        result[AppLanguage.environmentKey] = L10n.language.rawValue
        result["TERM"] = "xterm-256color"; result["SHELL"] = "/bin/zsh"
        result["LANG"] = result["LANG"] ?? "en_US.UTF-8"
        result["LC_CTYPE"] = result["LC_CTYPE"] ?? "en_US.UTF-8"
        result["HOME"] = result["HOME"] ?? NSHomeDirectory()
        result["USER"] = result["USER"] ?? NSUserName(); result["LOGNAME"] = result["USER"]
        result["PATH"] = result["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return result
    }
    private func prepareBridge() throws -> SessionBridge {
        if let bridge { return bridge }
        let next = try SessionBridge(executable: helperExecutable)
        next.onRequest = { [weak self] request, fd, pid in self?.handleBridge(request, client: fd, pid: pid) }
        next.onClientClosed = { [weak self] fd in
            guard let self, self.bridgeClient == fd else { return }
            self.bridgeClient = nil; self.disconnect()
        }
        bridge = next; return next
    }
    private func makeProcess() -> SessionProcess {
        let child = SessionProcess { [weak self] in self?.getWindowSize() ?? winsize() }
        child.onData = { [weak self] id, bytes in self?.receive(bytes, from: id) }
        child.onExit = { [weak self] id, code, error in self?.ended(id, exitCode: code, error: error) }
        return child
    }
    func start() {
        guard !isRunning, !isClosing, state != .closed else { return }; startRemote()
    }
    /// Reuse only a local tab. Validate before replacing any retry/authentication metadata.
    @discardableResult
    func connect(to profile: ConnectionProfile, startImmediately: Bool = true) throws -> Bool {
        guard state == .local || state == .localFailed else { return false }
        let configuration = try profile.configuration()
        isAuxiliaryTool = false; auxiliarySource = nil; auxiliaryTarget = nil; auxiliaryCommand = nil
        self.profile = profile; self.configuration = configuration; lastManualInvocation = nil
        tabAppearance.connectionColor = profile.tabColorRGB
        terminal.configureColors(id: profile.terminalPaletteID, legacy: profile.terminalColorScheme)
        if startImmediately { reconnect() }
        else { onChanged?() }
        return true
    }
    func startLocalShell() {
        if state == .disconnected, localProcess != nil { returnToLocal(exitCode: 130, force: true); return }
        guard remoteProcess == nil, localProcess == nil, stopIntent != .close else { return }
        endpointLabel = L10n.text("ssh_session.local", "\(NSUserName())")
        do {
            let control = try prepareBridge()
            let env = try control.shellEnvironment(environment())
            let child = makeProcess(); localProcess = child
            transition(.local, L10n.text("ssh_session.local_shell"), newTarget: true)
            feed(Array(L10n.text("ssh_session.r_n_switched_to_local_shell_r_n").utf8))
            child.child.startProcess(executable: "/bin/zsh", args: ["-il"], environment: env.map { "\($0.key)=\($0.value)" }, currentDirectory: localDirectory)
        } catch {
            transition(.localFailed, L10n.text("ssh_session.local_shell_failed_to_start_right_click_to_retry"), newTarget: true)
            feed(Array("\r\n\(error.localizedDescription)\r\n".utf8))
        }
    }
    private func startRemote() {
        reconnectTask?.cancel(); reconnectTask = nil
        if isAuxiliaryTool { launchAuxiliary(); return }
        if lastManualInvocation == nil, let saved = routeCatalogProvider?().connections.first(where: { $0.id == profile.id }),
           saved.host == configuration.host, saved.port == configuration.port, saved.username == configuration.username,
           let next = try? saved.configuration() {
            profile = saved; configuration = next; workbench?.connectionSettings = saved.workbench
        }
        if lastManualInvocation == nil, !(profile.workbench?.jumpHosts ?? []).isEmpty {
            jumpPreparation?.cancel(); jumpRoute?.close()
            do {
                let route = try ConnectionRoute.resolve(profile, catalog: routeCatalogProvider?() ?? Catalog())
                let controller = SSHJumpRouteController(); jumpRoute = controller
                controller.onStage = { [weak self] stage in self?.updateStatus(toolText("正在连接跳板：", "Connecting jump host: ") + stage) }
                transition(.connecting, toolText("准备跳板路径", "Preparing jump route"), newTarget: true)
                let ticket = inputGeneration
                jumpPreparation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await controller.prepare(route, passwords: passwords, preparePasswordAccess: preparePasswordAccess)
                        guard !Task.isCancelled, inputGeneration == ticket, state == .connecting else { controller.close(); return }
                        jumpPreparation = nil; startDestination()
                    } catch {
                        guard !Task.isCancelled, inputGeneration == ticket else { return }
                        jumpPreparation = nil; controller.close(); jumpRoute = nil
                        transition(.disconnected, error.localizedDescription, newTarget: true)
                    }
                }
            } catch { transition(.disconnected, error.localizedDescription, newTarget: true) }
            return
        }
        startDestination()
    }
    private func startDestination() {
        if isAuxiliaryTool { launchAuxiliary(); return }
        credentialPreparation?.cancel(); credentialPreparation = nil
        if lastManualInvocation == nil, configuration.authentication == .privateKey, passwords is LocalPasswords {
            transition(.connecting, toolText("正在准备加密私钥", "Preparing encrypted identity"), newTarget: true)
            let ticket = inputGeneration
            credentialPreparation = Task { [weak self] in
                guard let self else { return }
                do {
                    let arguments = try await VaultSSHIdentity.arguments(for: profile)
                    guard !Task.isCancelled, inputGeneration == ticket, state == .connecting else { return }
                    vaultIdentityArguments = arguments; credentialPreparation = nil; launchRemote()
                } catch {
                    guard !Task.isCancelled, inputGeneration == ticket else { return }
                    credentialPreparation = nil; transition(.disconnected, error.localizedDescription, newTarget: true)
                }
            }
            return
        }
        guard lastManualInvocation == nil, configuration.authentication == .password else {
            launchRemote(); return
        }
        // Wait for credential access before starting OpenSSH's login timeout.
        transition(.connecting, L10n.text("password_vault.preparing"), newTarget: true)
        let ticket = inputGeneration, account = profile.credentialAccount
        credentialPreparation = Task { [weak self] in
            guard let self else { return }
            var ready = false
            do {
                if let preparePasswordAccess { ready = try await preparePasswordAccess(account) }
                else { _ = try await passwords.password(account: account); ready = true }
            } catch is CancellationError {} catch {
                if !Task.isCancelled, inputGeneration == ticket {
                    feed(Array(("\r\n" + error.localizedDescription + "\r\n").utf8))
                }
            }
            guard !Task.isCancelled, inputGeneration == ticket, state == .connecting else { return }
            credentialPreparation = nil
            if ready { launchRemote() } else { returnToLocal(exitCode: 130) }
        }
    }
    private var vaultIdentityArguments: [String] = []
    private func launchAuxiliary() {
        guard let target = auxiliaryTarget, let command = auxiliaryCommand,
              auxiliarySource?.monitoringGeneration == target.generation, auxiliarySource?.state == .connected else {
            transition(.disconnected, toolText("原 SSH 会话已结束或重连", "Source SSH session ended or reconnected")); return
        }
        let child = makeProcess(); remoteProcess = child
        transition(.connected, toolText("容器终端 · ", "Container terminal · ") + target.endpointLabel, newTarget: true)
        configureTransfer(); transferState = TransferPresentation(); destination = nil
        endpointLabel = target.endpointLabel + " · " + profile.name
        var args = target.arguments(command: command, interactive: true)
        if let asset = target.interactiveAsset {
            auxiliaryBootstrapStarted = Date()
            auxiliaryBootstrap = SSHAssetBootstrap(asset: asset)
            args = Array(target.arguments.dropLast())
        }
        if let i = args.firstIndex(of: "-T") { args[i] = "-tt" }
        if let i = args.firstIndex(of: "RequestTTY=no") { args[i] = "RequestTTY=force" }
        var env = environment(); env["SSH_ASKPASS_REQUIRE"] = "never"
        child.child.startProcess(executable: "/usr/bin/ssh", args: args, environment: env.map { "\($0.key)=\($0.value)" })
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.auxiliarySource?.monitoringGeneration != target.generation || self.auxiliarySource?.state != .connected { self.remoteProcess?.stop() }
                if self.auxiliaryBootstrap != nil, Date().timeIntervalSince(self.auxiliaryBootstrapStarted) > 12 { self.remoteProcess?.stop() }
            }
        }
    }
    private func launchRemote() {
        retryDiagnostics = ""
        do {
            let control = try prepareBridge()
            // A manual command inherits its shell, including absent variables.
            var env = lastManualInvocation?.environment ?? environment()
            let child = makeProcess(); remoteProcess = child
            endpointLabel = lastManualInvocation?.endpoint ?? configuration.endpointLabel
            if lastManualInvocation == nil, let catalog = routeCatalogProvider?(), let route = try? ConnectionRoute.resolve(profile, catalog: catalog), route.count > 1 {
                endpointLabel += " · " + route.map(\.name).joined(separator: " → ")
            }
            transition(.connecting, L10n.text("ssh_session.connecting_to_ssh"), newTarget: true)
            if lastManualInvocation == nil, configuration.authentication == .password {
                askPassContext = try SSHAskPassContext(profile: profile, generation: inputGeneration, passwords: passwords)
                for item in askPassContext!.environment {
                    let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    env[String(pair[0])] = String(pair[1])
                }
            }
            configureTransfer(); transferState = TransferPresentation(); destination = nil
            timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickRemote() }
            }
            if let timer { RunLoop.main.add(timer, forMode: .common) }
            var connectionArguments = lastManualInvocation?.arguments ?? configuration.arguments
            if lastManualInvocation == nil, configuration.authentication == .privateKey, passwords is LocalPasswords {
                connectionArguments = VaultSSHIdentity.replacingIdentity(in: connectionArguments, with: vaultIdentityArguments)
            }
            if let jumpRoute, lastManualInvocation == nil { connectionArguments = jumpRoute.destinationArguments(profile) + connectionArguments }
            connectionChannel = nil; multiplexingSocketPath = nil; channelPreparationError = nil
            do {
                // Reserve a short, generation-owned address independently of the local
                // terminal bridge. SFTP/monitoring reuse this authenticated master later.
                let directory = try SSHMultiplexingDirectory(generation: inputGeneration)
                multiplexingDirectory = directory
                let path = directory.socketPath
                multiplexingSocketPath = path
                connectionArguments = RemoteMetricsCommand.masterOptions(socketPath: path) + connectionArguments
            } catch {
                channelPreparationError = error.localizedDescription
                connectionArguments = RemoteMetricsCommand.masterOptions(socketPath: "") + connectionArguments
            }
            onChanged?()
            let args = control.connectionArguments(connectionArguments, ticket: inputGeneration)
            child.child.startProcess(executable: "/usr/bin/ssh", args: args,
                environment: env.map { "\($0.key)=\($0.value)" }, currentDirectory: lastManualInvocation?.directory)
            askPassContext?.bind(sshPID: child.child.shellPid)
        } catch {
            feed(Array(L10n.text("ssh_session.r_nunable_to_start_ssh_r_n", "\(error.localizedDescription)").utf8))
            cleanRemote(); returnToLocal(exitCode: 1)
        }
    }
    private func handleBridge(_ request: SessionBridgeRequest, client: Int32, pid: pid_t) {
        guard xs_process_matches_executable(pid, helperExecutable) == 1 else { bridge?.finish(client, exitCode: 1); return }
        if request.kind == "connected", request.ticket == inputGeneration, state == .connecting,
           let remote = remoteProcess, xs_process_descends_from(pid, remote.child.shellPid) == 1 {
            let target: SessionTabTitle.Target?
            if let invocation = lastManualInvocation { target = .init(invocation: invocation) }
            else { target = .init(configuration: configuration) }
            tabName.connected(name: lastManualInvocation?.endpoint ?? profile.name, target: target)
            transition(.connected, L10n.text("ssh_session.ssh_connected_see_the_terminal_for_the_current_target"))
            bridge?.finish(client, exitCode: 0); return
        }
        if request.kind == "ssh", state == .local, bridgeClient == nil,
           let local = localProcess, xs_process_descends_from(pid, local.child.shellPid) == 1,
           let invocation = request.invocation {
            isAuxiliaryTool = false; auxiliarySource = nil; auxiliaryTarget = nil; auxiliaryCommand = nil
            bridgeClient = client; lastManualInvocation = invocation; localDirectory = invocation.directory
            startRemote(); return
        }
        bridge?.finish(client, exitCode: 1)
    }
    func disconnect() {
        reconnectTask?.cancel(); reconnectTask = nil; reconnectAttempt = 0
        guard canDisconnect else { return }
        stopIntent = .returnLocal; beginStop(.switching, L10n.text("ssh_session.disconnecting_ssh"), stopLocal: false)
        if remoteProcess == nil { returnToLocal(exitCode: 130) }
    }
    func reconnect() {
        reconnectTask?.cancel(); reconnectTask = nil; reconnectAttempt = 0
        guard !isClosing, state != .closed else { return }
        stopIntent = .reconnect
        if !isRunning { stopIntent = .returnLocal; startRemote(); return }
        rememberLocalDirectory()
        beginStop(.switching, L10n.text("ssh_session.reconnecting"), stopLocal: true)
    }
    func close() {
        reconnectTask?.cancel(); reconnectTask = nil
        guard state != .closed, stopIntent != .close else { return }
        stopIntent = .close
        beginStop(.closing, L10n.text("ssh_session.closing_terminal"), stopLocal: true)
        finishStopIfReady()
    }
    private func rememberLocalDirectory() {
        guard let local = localProcess else { return }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if xs_process_directory(local.child.shellPid, &path, Int32(path.count)) == 1 { localDirectory = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }
    private func beginStop(_ next: TerminalSessionState, _ text: String, stopLocal: Bool) {
        jumpPreparation?.cancel(); jumpPreparation = nil; jumpRoute?.close(); jumpRoute = nil
        credentialPreparation?.cancel(); credentialPreparation = nil
        interruptTransfer(L10n.text("ssh_session.ssh_disconnected_file_transfer_stopped"))
        connectionChannel = nil; multiplexingSocketPath = nil; channelPreparationError = nil
        transition(next, text, newTarget: true)
        askPassContext?.close(); askPassContext = nil; dismissChooser()
        timer?.invalidate(); timer = nil; transfer.connectionClosed()
        remoteProcess?.stop()
        if stopLocal { localProcess?.stop() }
    }
    private func cleanRemote() {
        auxiliaryBootstrap = nil; auxiliaryOutputRoute = TerminalTargetRoute()
        jumpRoute?.close(); jumpRoute = nil
        connectionChannel = nil; multiplexingSocketPath = nil; channelPreparationError = nil
        // beginStop invalidates consumers immediately; remove the address only after
        // the master exits, so an old process cannot unlink a reconnect's socket.
        multiplexingDirectory?.close(); multiplexingDirectory = nil
        askPassContext?.close(); askPassContext = nil; clearWriter()
        dismissChooser(); timer?.invalidate(); timer = nil; transfer.connectionClosed()
        remoteProcess = nil
    }
    private func returnToLocal(exitCode: Int32, force: Bool = false) {
        if !force && !preferences[.autoLocal] {
            transition(.disconnected, L10n.text("terminal_improvements.disconnected"), newTarget: true)
            feed(Array(("\r\n[" + L10n.text("terminal_improvements.disconnected") + "]\r\n").utf8)); return
        }
        stopIntent = .returnLocal
        if localProcess != nil {
            endpointLabel = L10n.text("ssh_session.local", "\(NSUserName())")
            transition(.local, L10n.text("ssh_session.local_shell"), newTarget: true)
            feed(Array(L10n.text("ssh_session.r_n_switched_to_local_shell_r_n").utf8))
            if let client = bridgeClient { bridgeClient = nil; bridge?.finish(client, exitCode: exitCode) }
        } else { startLocalShell() }
    }
    private func finishStopIfReady() {
        guard !isRunning else { return }
        if let client = bridgeClient { bridgeClient = nil; bridge?.finish(client, exitCode: 130) }
        if stopIntent == .reconnect {
            stopIntent = .returnLocal; startRemote()
        } else if stopIntent == .close {
            bridge?.close(); bridge = nil
            transition(.closed, L10n.text("ssh_session.terminal_closed"), newTarget: true); transferWindow?.window?.close(); onFinished?()
        }
    }
    private func receive(_ bytes: ArraySlice<UInt8>, from id: UUID) {
        guard !bytes.isEmpty else { return }
        if remoteProcess?.id == id, isAuxiliaryTool {
            guard state == .connected, auxiliarySource?.monitoringGeneration == auxiliaryTarget?.generation,
                  auxiliarySource?.state == .connected else { remoteProcess?.stop(); return }
            if auxiliaryBootstrap == nil, auxiliaryTarget?.interactiveAsset != nil {
                auxiliaryOutputRoute.consume(Data(bytes))
                if auxiliaryOutputRoute.isMenu { remoteProcess?.stop(); return }
            }
        }
        if remoteProcess?.id == id, auxiliaryBootstrap != nil {
            do {
                if let input = try auxiliaryBootstrap?.consume(Data(bytes)) { _ = enqueue(Array(input.utf8)) }
                if let identity = auxiliaryBootstrap?.identity, let command = auxiliaryCommand {
                    auxiliaryBootstrap = nil
                    let routed = auxiliaryTarget?.routedCommand(command, interactive: true) ?? "false"
                    _ = enqueue(Array(("exec sh -c " + ShellArgument.quote(SSHAssetBootstrap.guardCommand(identity) + routed) + "\r").utf8))
                }
            } catch {
                auxiliaryBootstrap = nil
                feed(Array((error.localizedDescription + "\r\n").utf8)); remoteProcess?.stop()
            }
            return
        }
        if remoteProcess?.id == id, state.isRemote, !disconnecting {
            if state == .connecting, reconnectAttempt > 0 {
                retryDiagnostics = String((retryDiagnostics + String(decoding: bytes, as: UTF8.self)).suffix(4096))
            }
            activity.recordReceived(generation: inputGeneration)
            if state == .connected { transfer.consume(Array(bytes)) } else { feed(Array(bytes)) }
        }
        else if localProcess?.id == id, state == .local {
            activity.recordReceived(generation: inputGeneration); feed(Array(bytes))
        }
    }
    private func ended(_ id: UUID, exitCode: Int32?, error: String?) {
        if remoteProcess?.id == id {
            let retryingTransport = state == .connecting && reconnectAttempt > 0 && askPassContext?.preventsAutomaticRetry != true && !SSHReconnectPolicy.requiresUserAction(retryDiagnostics)
            let unexpected = (state == .connected || retryingTransport) && !disconnecting && exitCode != 0 && automaticReconnectEnabled && lastManualInvocation == nil && !isAuxiliaryTool
            if let connectedSince, ProcessInfo.processInfo.systemUptime - connectedSince > 60 { reconnectAttempt = 0 }
            connectedSince = nil
            interruptTransfer(L10n.text("ssh_session.ssh_disconnected_file_transfer_stopped"))
            cleanRemote()
            if unexpected, let delay = SSHReconnectPolicy.delay(after: reconnectAttempt) {
                reconnectAttempt += 1
                transition(.disconnected, toolText("连接中断，", "Connection lost, retry in ") + "\(delay)s (\(reconnectAttempt)/3)", newTarget: true)
                let ticket = inputGeneration
                reconnectTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self, inputGeneration == ticket, state == .disconnected else { return }
                    guard automaticReconnectEnabled else { updateStatus(toolText("自动重连已取消", "Automatic reconnect cancelled")); return }
                    startRemote()
                }
                return
            }
            feed(Array("\r\n[\(error ?? L10n.text("ssh_session.ssh_exited_exit_code", "\(exitCode ?? 130)"))]\r\n".utf8))
            if stopIntent == .returnLocal { returnToLocal(exitCode: exitCode ?? 130) }
            else { finishStopIfReady() }
        } else if localProcess?.id == id {
            localProcess = nil
            if let error, stopIntent == .returnLocal, remoteProcess == nil {
                transition(.localFailed, error + L10n.text("ssh_session.right_click_to_retry"), newTarget: true)
            } else if stopIntent == .returnLocal {
                close()
            } else { finishStopIfReady() }
        }
    }
    @discardableResult
    func sendCommand(_ text: String, execute: Bool, expectedGeneration: UUID? = nil, focusTerminal: Bool = true) -> Bool {
        guard canSendCommands, expectedGeneration == nil || expectedGeneration == inputGeneration else {
            message(L10n.text("common.command_not_sent"), L10n.text("ssh_session.the_terminal_cannot_accept_input_a_transfer_is_active")); return false
        }
        do {
            guard try enqueueCommandText(text, execute: execute) else { return false }
            if focusTerminal { ownerWindow?.makeFirstResponder(terminal) }; return true
        } catch { message(L10n.text("common.command_not_sent"), error.localizedDescription); return false }
    }
    /// Explicit input to a captured terminal can answer authentication prompts, just like typing.
    /// Composer/broadcast delivery must continue to use sendCommand and canSendCommands.
    @discardableResult
    func sendInteractiveInput(_ text: String, execute: Bool, expectedGeneration: UUID) throws -> Bool {
        guard canAcceptInput, !isAIExecuting, expectedGeneration == inputGeneration else { return false }
        return try enqueueCommandText(text, execute: execute)
    }
    private func enqueueCommandText(_ text: String, execute: Bool) throws -> Bool {
        try QuickCommand(name: L10n.text("common.send"), text: text, mode: execute ? .execute : .send).validate()
        hasPendingTerminalInput = !execute && !text.isEmpty
        if state == .connected, !isAIExecuting {
            if execute {
                observeTargetCommand(text); terminalInputLine = Data(); terminalInputEdited = false
            } else { observeTypedTargetInput(Array(text.utf8)) }
        }
        let accepted = enqueue(Array(text.utf8) + (execute ? [13] : []), aiOperation: aiCommand?.id)
        if accepted, !isAIExecuting { codexLease?.sharedInput() }
        return accepted
    }
    private func observeTargetCommand(_ text: String) {
        let revision = terminalTarget.revision
        terminalTarget.submitted(text)
        if revision != terminalTarget.revision { targetContextChanged() }
    }
    private func observeTypedTargetInput(_ bytes: [UInt8]) {
        for byte in bytes {
            switch byte {
            case 13, 10:
                let submitted: String
                if !terminalInputEdited { submitted = String(decoding: terminalInputLine, as: UTF8.self) }
                else {
                    let snapshot = terminal.terminalStateSnapshot()
                    let rows = snapshot.visibleRows.filter { $0.row <= snapshot.cursor.row }
                    var line = rows.last?.text ?? "", index = rows.count - 1
                    while index > 0, rows[index].isWrapped, line.utf8.count < 4096 {
                        index -= 1; line = rows[index].text + line
                    }
                    submitted = line.range(of: "[#$%>] ", options: [.regularExpression, .backwards]).map { String(line[$0.upperBound...]) } ?? ""
                }
                terminalInputLine = Data(); terminalInputEdited = false
                observeTargetCommand(submitted)
            case 3, 21: terminalInputLine = Data(); terminalInputEdited = false
            case 8, 127: if !terminalInputLine.isEmpty { terminalInputLine.removeLast() }
            case 9, 27: terminalInputEdited = true
            case 0...31: if !terminalInputLine.isEmpty { terminalInputEdited = true }
            default:
                if terminalInputLine.count < 4096 { terminalInputLine.append(byte) }
                else { terminalInputEdited = true }
            }
        }
    }
    private func targetContextChanged() {
        let previousTarget = monitoringGeneration
        targetEpoch = UUID()
        InteractiveAssetChannel.invalidate(previousTarget)
        NotificationCenter.default.post(name: Self.lifecycleChanged, object: self)
        onChanged?()
    }
    @discardableResult
    private func enqueue(_ bytes: [UInt8], owner: UUID? = nil, aiOperation: UUID? = nil) -> Bool {
        guard state.acceptsInput, !disconnecting, process != nil, !bytes.isEmpty else { return false }
        guard queuedBytes + bytes.count <= 512 * 1024 else {
            interruptTransfer(L10n.text("ssh_session.send_queue_exceeded_the_limit_the_connection_was_stopped")); if state.isRemote { disconnect() } else { close() }; return false
        }
        outgoing.append(QueuedInput(bytes: bytes[...], lease: owner, aiOperation: aiOperation)); queuedBytes += bytes.count; pumpWriter(); return true
    }
    private func pumpWriter() {
        guard !writing, codexWriteRetry == nil, let process, state.acceptsInput, !disconnecting else { return }
        // Cancellation can race a partial write. Discard the remaining payload,
        // including its final Return, before forwarding the interrupt.
        while let operation = outgoing.first?.aiOperation, operation != aiCommand?.id {
            queuedBytes -= outgoing.removeFirst().bytes.count
        }
        while let head = outgoing.first, head.lease != nil {
            guard canAcceptCodexInput, head.lease == codexLease?.id else { endCodexControl(); return }
            do {
                let count = try process.writeAvailableInput(head.bytes)
                if count > 0 {
                    outgoing[0].bytes = head.bytes.dropFirst(count); queuedBytes -= count
                    let sent = Array(head.bytes.prefix(count))
                    if outgoing[0].bytes.isEmpty { outgoing.removeFirst() }
                    observeAcceptedInput(sent)
                    activity.recordSent(generation: inputGeneration)
                }
                if count < head.bytes.count {
                    codexWriteRetry = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
                        self?.codexWriteRetry = nil; self?.pumpWriter()
                    }
                    return
                }
            } catch { endCodexControl(); return }
        }
        guard let head = outgoing.first else { return }
        writing = true
        // A burst of continuation lines can overrun an interactive SSH PTY's
        // input buffer. Keep the AI payload at the front of the FIFO until sent.
        let bytes = head.aiOperation == nil ? head.bytes : head.bytes.prefix(512)
        let ticket = generation, activityGeneration = inputGeneration
        process.send(data: bytes) { [weak self] result in
            Task { @MainActor in
                guard let self, self.generation == ticket else { return }
                if case .success = result, bytes.count < head.bytes.count {
                    self.outgoing[0].bytes = head.bytes.dropFirst(bytes.count); self.queuedBytes -= bytes.count
                    try? await Task.sleep(for: .milliseconds(15))
                    guard self.generation == ticket else { return }
                } else if !self.outgoing.isEmpty {
                    self.queuedBytes -= self.outgoing.removeFirst().bytes.count
                }
                self.writing = false
                switch result {
                case .success:
                    self.activity.recordSent(generation: activityGeneration); self.pumpWriter()
                case .failure:
                    self.interruptTransfer(L10n.text("ssh_session.unable_to_write_to_the_terminal_the_connection_was"))
                    if self.state.isRemote { self.disconnect() } else { self.close() }
                }
            }
        }
    }
    func requestUpload(urls: [URL]? = nil) {
        guard canUpload else { message(L10n.text("ssh_session.unable_to_start_upload"), L10n.text("ssh_session.establish_an_ssh_connection_and_wait_for_any_current")); return }
        if let urls { confirmUpload(urls); return }
        guard let ownerWindow, ownerWindow.attachedSheet == nil else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.message = L10n.text("ssh_session.choose_files_to_upload_you_will_then_confirm_the")
        chooser = panel
        panel.beginSheetModal(for: ownerWindow) { [weak self] result in
            guard let self, self.chooser === panel else { return }
            self.chooser = nil
            if result == .OK { self.confirmUpload(panel.urls) }
        }
    }
    private func confirmUpload(_ urls: [URL]) {
        guard canUpload else { return }
        let ticket = inputGeneration
        guard urls.count <= TransferLimits.fileCount else { message(L10n.text("ssh_session.too_many_files"), L10n.text("ssh_session.each_batch_supports_up_to_256_regular_files")); return }
        let names = urls.prefix(5).map(\.lastPathComponent).joined(separator: "\n")
        guard confirm(L10n.text("ssh_session.upload_to", "\(displayName)"),
            L10n.text("ssh_session.endpoint_n_nfiles_n_nconfirm_that_the_terminal_is", "\(endpointLabel)", "\(names)", "\(urls.count)"),
            accept: L10n.text("ssh_session.confirm_upload")) else { return }
        guard canUpload, inputGeneration == ticket else { return }
        do {
            let preparationStarted = ProcessInfo.processInfo.systemUptime
            let files = try urls.map { try UploadFile(url: $0) }
            let preparationSeconds = ProcessInfo.processInfo.systemUptime - preparationStarted
            Self.transferLogger.notice("code=prepare-files count=\(files.count) elapsed=\(preparationSeconds)s")
            try transfer.prepareUpload(files)
            rememberUploadFiles(urls, files: files)
            enqueue(Array("rz -E\r".utf8))
        } catch { message(L10n.text("ssh_session.upload_not_started"), error.localizedDescription) }
    }
    @discardableResult
    func cancelTransfer() -> Bool {
        guard isTransferring else { return false }
        let batch = transferState.batchID
        let approved = approveTransferCancellation?() ?? confirm(L10n.text("ssh_session.cancel_transfer_and_disconnect", "\(displayName)"), L10n.text("ssh_session.canceling_disconnects_this_tab_to_prevent_remaining_file_data"), accept: L10n.text("common.cancel_disconnect"))
        guard approved, isTransferring, transferState.batchID == batch else { return false }
        transferState.cancel(); transfer.cancel(); return true
    }
    private func handleTransfer(_ event: ZTransferEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        transferState.consume(event, at: now)
        switch event {
        case let .started(upload):
            if outgoing.contains(where: { $0.lease != nil }) { endCodexControl() }
            destination = nil; lastProgressUpdate = 0; transferDiagnostics.removeAll()
            if !upload { transferState.localDirectory = nil }
            publishTransfer()
        case .chooseUpload: selectFilesForRemoteRequest()
        case let .offer(offer): selectDestination(offer)
        case let .progress(_, bytes, total), let .sending(_, bytes, total):
            if transferState.upload {
                if let url = transfer.currentUploadURL { transferState.localDirectory = url.deletingLastPathComponent() }
            }
            if now - lastProgressUpdate < 0.08 && bytes < total { return }
            lastProgressUpdate = now
        case .fileStarted:
            if let url = transfer.currentUploadURL { transferState.localDirectory = url.deletingLastPathComponent() }
        case .stage, .retry, .completionNotice, .saved: break
        case .completed: destination = nil
        case .failed: disconnect()
        }
        publishTransfer(); onChanged?()
    }
    private func tickRemote() {
        if state == .connected, let targetEpoch, remoteProcess?.sshTerminalWasRestored() == true {
            InteractiveAssetChannel.releaseIfPrimaryClosed(targetEpoch)
        }
        transfer.tick()
        guard transferState.isActive else { return }
        let now = ProcessInfo.processInfo.systemUptime
        transferState.tick(at: now)
        // Update wait duration / stalled rate without needing another network packet.
        if now - lastProgressUpdate >= 0.25 {
            lastProgressUpdate = now; publishTransfer(); onChanged?()
        }
    }
    private func publishTransfer() {
        guard transferState.phase != .idle else { return }
        if transferWindow == nil {
            let controller = TransferWindowController(sessionName: { [weak self] in self?.displayName ?? L10n.text("ssh_session.closed_session") })
            controller.onCancel = { [weak self] in self?.cancelTransfer() ?? false }
            transferWindow = controller
        }
        transferWindow?.update(transferState, ownerWindow: ownerWindow)
    }
    private func interruptTransfer(_ reason: String) {
        guard transferState.isActive else { return }
        transferState.interrupt(reason); publishTransfer()
    }
    private func dismissChooser() {
        let panel = chooser; chooser = nil; panel?.cancel(nil)
    }
    private func rememberUploadFiles(_ urls: [URL], files: [UploadFile]) {
        if let first = files.first {
            transferState.beginFile(name: first.name, size: first.size, at: ProcessInfo.processInfo.systemUptime)
            transferState.localDirectory = urls.first?.deletingLastPathComponent()
        }
        publishTransfer()
    }
    private func selectFilesForRemoteRequest() {
        guard let transferHost = transferWindow?.window, transferHost.attachedSheet == nil else { transfer.cancel(reason: L10n.text("ssh_session.unable_to_open_the_file_picker")); return }
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = L10n.text("ssh_session.is_requesting_files_only_files_you_explicitly_select_here", "\(displayName)")
        chooser = panel
        panel.beginSheetModal(for: transferHost) { [weak self] result in
            guard let self, self.chooser === panel else { return }; self.chooser = nil
            guard self.isTransferring else { return }
            guard result == .OK else { self.transferState.cancel(); self.transfer.cancel(); return }
            do {
                let files = try panel.urls.map { try UploadFile(url: $0) }
                self.rememberUploadFiles(panel.urls, files: files); try self.transfer.selectUpload(files)
            }
            catch { self.transfer.cancel(reason: error.localizedDescription) }
        }
    }
    private func selectDestination(_ offer: ZOffer) {
        if let destination {
            do { try transfer.acceptDownload(in: destination) }
            catch { transfer.cancel(reason: error.localizedDescription) }
            return
        }
        publishTransfer()
        guard let transferHost = transferWindow?.window, transferHost.attachedSheet == nil else { transfer.cancel(reason: L10n.text("ssh_session.unable_to_open_the_download_folder_picker")); return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false; panel.prompt = L10n.text("ssh_session.receive_this_batch")
        panel.message = L10n.text("ssh_session.from_nchoose_a_download_folder_for_this_sz_batch", "\(displayName)", "\(offer.name)", "\(ByteCountFormatter.string(fromByteCount: offer.size, countStyle: .file))")
        chooser = panel
        panel.beginSheetModal(for: transferHost) { [weak self] result in
            guard let self, self.chooser === panel else { return }; self.chooser = nil
            guard self.isTransferring else { return }
            guard result == .OK, let url = panel.url else { self.transferState.cancel(); self.transfer.cancel(); return }
            do {
                self.destination = url; self.transferState.localDirectory = url; self.publishTransfer()
                try self.transfer.acceptDownload(in: url)
            }
            catch { self.transfer.cancel(reason: error.localizedDescription) }
        }
    }
    private func updateStatus(_ value: String) { statusText = value; onChanged?() }
    func getWindowSize() -> winsize {
        let size = terminal.terminalDimensions
        return winsize(ws_row: UInt16(clamping: max(1, size.rows)), ws_col: UInt16(clamping: max(1, size.cols)), ws_xpixel: 0, ws_ypixel: 0)
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        var size = getWindowSize()
        _ = localProcess?.child.updateWindowSize(&size); _ = remoteProcess?.child.updateWindowSize(&size)
        codexLease?.changed(); onChanged?(); onOutputChanged?()
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if receiveTerminalInput(data) { codexLease?.sharedInput() }
    }
    func sendTerminalReply(source: TerminalView, data: ArraySlice<UInt8>) {
        _ = receiveTerminalInput(data)
    }
    private func receiveTerminalInput(_ data: ArraySlice<UInt8>) -> Bool {
        if isAIExecuting {
            if Array(data) == [3] { cancelAICommand(error: CancellationError(), interrupt: true) }
            else if acceptsAIInput { _ = enqueue(Array(data)) }
            else { NSSound.beep() }
            return false
        }
        guard canAcceptInput else { return false }
        let bytes = Array(data)
        observeAcceptedInput(bytes)
        return enqueue(bytes)
    }
    private func observeAcceptedInput(_ data: [UInt8]) {
        // Transient input observation prevents fast typing or wrapped lines from
        // outrunning remote echo. Nothing here supplies identity or is logged.
        if state == .connected { observeTypedTargetInput(data) }
        if data.last == 13 || data.last == 10 || data == [3] || data == [21] { hasPendingTerminalInput = false }
        else if !data.isEmpty { hasPendingTerminalInput = true }
    }
    func executeAICommand(_ command: String, generation: UUID, timeout: TimeInterval = 30, allowsInteractiveInput: Bool = false, displayCommand: String? = nil) async throws -> AITerminalResult {
        guard generation == inputGeneration, state == .connected, canSendCommands, codexLease == nil, !hasPendingTerminalInput else {
            throw AIError.toolDenied("当前终端不可执行命令、存在未提交输入，或已有 AI 命令正在运行。请回到空闲 Shell 提示符后重试。")
        }
        observeTargetCommand(command)
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let operation = AITerminalOperation(id: id, generation: generation, allowsInteractiveInput: allowsInteractiveInput, displayCommand: displayCommand ?? command)
                operation.completion = { continuation.resume(with: $0) }
                aiCommand = operation
                operation.timer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.cancelAICommand(error: AIError.toolDenied("终端命令等待超时，已发送中断；请核对终端状态。"), interrupt: true) }
                }
                do {
                    guard try enqueueCommandText(operation.capture.commandLine(command), execute: true) else {
                        cancelAICommand(error: AIError.toolDenied("终端未接受命令。"), interrupt: false); return
                    }
                    onChanged?()
                } catch { cancelAICommand(error: error, interrupt: false) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.aiCommand?.id == id else { return }
                self?.cancelAICommand(error: CancellationError(), interrupt: true)
            }
        }
    }
    private func cancelAICommand(error: Error, interrupt: Bool) {
        guard let operation = aiCommand else { return }; aiCommand = nil
        if operation.generation == inputGeneration {
            let remaining = Array(operation.capture.remainingDisplayOutput())
            if !remaining.isEmpty { terminal.feed(byteArray: remaining[...]); onOutputChanged?() }
        }
        if interrupt, operation.generation == inputGeneration, canAcceptInput { _ = enqueue([3]) }
        operation.finish(.failure(error)); onChanged?()
    }
    func setTerminalTitle(source: TerminalView, title: String) {
        guard state == .connected, tabName.updateTerminalTitle(title) else { return }
        onChanged?()
    }
    // OSC observation carries the connection generation; generic deferred view
    // callbacks cannot distinguish an old PTY from its replacement.
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { onOutputChanged?() }
    func bell(source: TerminalView) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastBell >= 0.5 else { return }; lastBell = now
        activity.recordBell(generation: inputGeneration)
        if preferences[.audibleBell] { NSSound.beep() }
        if preferences[.visualBell] {
            view.layer?.borderWidth = 3; view.layer?.borderColor = NSColor.systemOrange.cgColor
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                self?.view.layer?.borderWidth = 0
            }
        }
    }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard source === terminal, let url = TerminalLinkPolicy.url(link),
              terminal.userIsOpeningLink else { return }
        let allowed = approveLink?(url) ?? confirm(L10n.text("terminal_improvements.open_link"), url.absoluteString,
                                                  accept: L10n.text("terminal_improvements.open"))
        if allowed { openLink(url) }
    }
    func clipboardCopy(source: TerminalView, content: Data) {
        // Legacy callbacks carry no transport generation. Only the OSC observer
        // below may reach the clipboard, including during a nested modal loop.
    }
    func clipboardRead(source: TerminalView) -> Data? { nil }
    private func copyRemoteClipboard(_ content: Data) {
        guard preferences[.clipboardWrite], content.count <= 65536,
              let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
    private func readRemoteClipboard() -> Data? {
        guard preferences[.clipboardRead], !clipboardPromptActive,
              canAcceptInput, ProcessInfo.processInfo.systemUptime - lastClipboardRead > 1 else { return nil }
        let ticket = inputGeneration
        lastClipboardRead = ProcessInfo.processInfo.systemUptime; clipboardPromptActive = true
        defer { clipboardPromptActive = false }
        let allowed = approveClipboardRead?() ?? confirm(L10n.text("terminal_improvements.clipboard_read_title"),
            L10n.text("terminal_improvements.clipboard_read_message", endpointLabel), accept: L10n.text("terminal_improvements.allow_once"))
        guard allowed, ticket == inputGeneration, canAcceptInput,
              let text = NSPasteboard.general.string(forType: .string), text.utf8.count <= 65536 else { return nil }
        return Data(text.utf8)
    }
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { [] }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
    func resetTerminal() {
        guard !isTransferring else { return }
        (terminal.window as? DocklarkWindow)?.cancelArrowKeys(for: terminal)
        terminal.resetConnectionState(); shellIntegration = ShellIntegrationState(); codexLease?.changed()
        onChanged?()
    }
    func navigateCommand(backward: Bool) {
        terminal.revealSemanticPrompt(backward: backward)
    }
    func chooseShellIntegration() {
        guard canSendCommands else { return }
        let ticket = inputGeneration, alert = NSAlert()
        alert.messageText = L10n.text("terminal_improvements.shell_integration")
        alert.informativeText = L10n.text("terminal_improvements.choose_shell", endpointLabel)
        alert.addButton(withTitle: "Bash"); alert.addButton(withTitle: "Zsh")
        alert.addButton(withTitle: L10n.text("common.cancel"))
        let response = alert.runModal()
        guard ticket == inputGeneration, canSendCommands,
              response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }
        installShellIntegration(zsh: response == .alertSecondButtonReturn)
    }
    func installShellIntegration(zsh: Bool) {
        guard canSendCommands else { return }
        _ = sendCommand(ShellIntegrationScripts.command(zsh: zsh), execute: true)
    }
    @discardableResult
    func handleDroppedFiles(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, urls.count <= 256, urls.allSatisfy(\.isFileURL) else { return false }
        if state == .local {
            let text = urls.map { SessionBridge.shellQuote($0.path) }.joined(separator: " ")
            // Control characters in a filename require a file chooser, never raw PTY input.
            guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  (try? TerminalPastePolicy.needsConfirmation(text)) == false else { return false }
            return sendCommand(text, execute: false)
        }
        guard canUpload else { return false }; requestUpload(urls: urls); return true
    }
    private func observeShellEvents() {
        let ticket = inputGeneration
        oscObservation = terminal.observeOscEvents { [weak self] event in
            guard [7, 52, 133].contains(event.code) else { return }
            DispatchQueue.main.async {
                guard let self, self.inputGeneration == ticket else { return }
                self.consumeShellEvent(event)
            }
        }
    }
    func consumeShellEvent(_ event: TerminalOscEvent) {
        if event.code == 52 {
            guard let text = String(bytes: event.payload, encoding: .utf8), let separator = text.firstIndex(of: ";") else { return }
            let selection = String(text[..<separator]), payload = String(text[text.index(after: separator)...])
            guard selection.utf8.count <= 16, selection.allSatisfy({ "cpqs01234567".contains($0) }) else { return }
            if payload == "?", let data = readRemoteClipboard() {
                _ = enqueue(Array(("\u{1b}]52;" + (selection.isEmpty ? "c" : selection) + ";" + data.base64EncodedString() + "\u{1b}\\").utf8))
            } else if payload.utf8.count <= 90_000, let data = Data(base64Encoded: payload) {
                copyRemoteClipboard(data)
            }
            return
        }
        let completed = shellIntegration.consume(code: event.code, payload: String(decoding: event.payload, as: UTF8.self))
        if completed { codexLease?.shellCompleted(shellIntegration.exitStatus) }
        if completed && preferences[.completionBell] { bell(source: terminal) }
        if event.code == 7 || completed { onChanged?() }
    }
    private func updateBroadcastIndicator() {
        broadcastButton.isHidden = broadcastSources.isEmpty
        let names = broadcastSources.keys.compactMap { broadcastSourceNames[$0] }.sorted()
        let sources = names.joined(separator: "、")
        let caption = names.count > 1 ? toolText("\(names.count) 个命令栏", "\(names.count) composers") : sources
        broadcastButton.title = L10n.text("terminal_improvements.broadcast_target") + (names.isEmpty ? "" : " · " + caption)
        broadcastButton.toolTip = L10n.text("terminal_improvements.broadcast_help") + (names.isEmpty ? "" : "\n" + toolText("来源：", "Sources: ") + sources)
        broadcastButton.setAccessibilityLabel(broadcastButton.toolTip)
    }
    @objc private func stopBroadcast() { Array(broadcastSources.values).forEach { $0() } }

}
