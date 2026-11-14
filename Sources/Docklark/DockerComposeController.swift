import AppKit
import SessionCore

@MainActor
final class DockerComposeCoordinator {
    static let shared = DockerComposeCoordinator()
    private var windows: [UUID: DockerComposeController] = [:]
    func open(_ session: SSHSession, file: SFTPRemotePath? = nil) {
        let controller: DockerComposeController
        if let existing = windows[session.id], existing.generation == session.monitoringGeneration, existing.isOpen {
            controller = existing
        } else {
            windows[session.id]?.close()
            controller = DockerComposeController(session: session)
            windows[session.id] = controller
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.refresh()
        if let file { controller.configure(file: file) }
    }
}

@MainActor
final class DockerComposeController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let generation: UUID
    private weak var session: SSHSession?
    private let endpoint: String
    private let defaults: UserDefaults
    private let table = NSTableView()
    private let projects = NSPopUpButton()
    private let services = NSPopUpButton()
    private let information = NSTextField(wrappingLabelWithString: "")
    let status = NSTextField(wrappingLabelWithString: "")
    private let output = NSTextView()
    private var outputBytes = Data()
    private var lastOutputDisplay = Date.distantPast
    private var operationNotice = ""
    private var specifications: [ComposeProject] = []
    private var configurationError: String?
    private var inventory: ComposeInventory?
    private var names: [String] = []
    private var displayed: [ComposeService] = []
    private var cancelQuery: (() -> Void)?
    private var cancelOperation: (() -> Void)?
    private var timer: Timer?
    private var epoch = UUID()
    private var open = true
    private var actionButtons: [ComposeAction: NSButton] = [:]
    private var cancelButton: NSButton?
    private var preferenceKey: String { "Docklark.Compose.Projects." + endpoint }
    var isOpen: Bool { open }
    private var current: Bool { open && session?.canOpenSFTP == true && session?.monitoringGeneration == generation }
    private var selectedName: String? { projects.titleOfSelectedItem }
    private var selectedProject: ComposeProject? {
        guard let name = selectedName else { return nil }
        return specifications.first { $0.name == name } ?? inventory?.discoveredProject(inventory?.actualProjectName(name) ?? name)
    }
    private var selectedService: String? { services.indexOfSelectedItem > 0 ? services.titleOfSelectedItem : nil }

    init(session: SSHSession, defaults: UserDefaults = .standard) {
        self.session = session
        self.defaults = defaults
        generation = session.monitoringGeneration
        endpoint = session.monitoringEndpointLabel
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 730), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Compose · " + endpoint
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 840, height: 560)
        super.init(window: window)
        window.delegate = self
        do { specifications = try readSavedProjects() }
        catch { configurationError = toolText("项目记录无法读取，请修复后保存。", "Project records are unreadable. Repair them before saving.") }
        build()
        window.center()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.current { self.cancelQuery?(); self.cancelOperation?(); self.updateControls(); self.status.stringValue = toolText("原 SSH 会话已断开或重连。", "Source SSH session ended or reconnected.") }
                else if window.isVisible && self.cancelOperation == nil { self.refresh() }
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("Use init(session:)") }
    private func build() {
        projects.identifier = .init("Docklark.Compose.Projects")
        projects.setAccessibilityLabel(toolText("Compose 项目", "Compose project"))
        projects.target = self; projects.action = #selector(projectChanged)
        services.setAccessibilityLabel(toolText("Compose 服务范围", "Compose services"))
        let add = ActionButton(toolText("添加配置…", "Add configuration…")) { [weak self] in self?.configure() }
        let edit = ActionButton(toolText("项目设置…", "Project settings…")) { [weak self] in self?.configure(existing: self?.selectedProject, suggestedName: self?.selectedName) }
        let file = ActionButton(toolText("编辑配置…", "Edit configuration…")) { [weak self] in self?.editFile() }
        let remove = ActionButton(toolText("移除记录", "Forget project")) { [weak self] in self?.forgetProject() }
        let refresh = ActionButton(toolText("刷新", "Refresh")) { [weak self] in self?.refresh() }
        let top = NSStackView(views: [projects, services, add, edit, file, remove, refresh])
        top.spacing = 7
        projects.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = NSStackView()
        actions.spacing = 5
        for (action, title) in [(ComposeAction.up, "Up…"), (.start, "Start…"), (.stop, "Stop…"), (.restart, "Restart…"), (.pull, "Pull…"), (.down, "Down…"), (.logs, toolText("日志", "Logs")), (.status, toolText("状态", "Status")), (.validate, toolText("核对配置", "Check configuration"))] {
            let button = ActionButton(title) { [weak self] in self?.run(action) }
            button.identifier = .init("Docklark.Compose." + action.rawValue)
            actionButtons[action] = button
            actions.addArrangedSubview(button)
        }
        let cancel = ActionButton(toolText("停止当前操作", "Cancel operation")) { [weak self] in self?.cancelOperation?() }
        cancel.identifier = .init("Docklark.Compose.Cancel")
        cancelButton = cancel
        actions.addArrangedSubview(cancel)
        actions.addArrangedSubview(NSView())
        table.delegate = self; table.dataSource = self
        table.rowHeight = 29; table.style = .fullWidth
        for (id, title, width) in [("service", "Service", 140.0), ("container", toolText("容器", "Container"), 200.0), ("state", toolText("状态", "State"), 110.0), ("image", toolText("镜像", "Image"), 280.0), ("exit", "Exit", 60.0)] {
            let column = NSTableColumn(identifier: .init(id)); column.title = title; column.width = width; table.addTableColumn(column)
        }
        table.identifier = .init("Docklark.Compose.Services")
        let list = NSScrollView(); list.documentView = table; list.hasVerticalScroller = true; list.hasHorizontalScroller = true
        list.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        information.font = .systemFont(ofSize: 11); information.isSelectable = true
        output.isEditable = false; output.isRichText = false
        output.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        output.isVerticallyResizable = true; output.autoresizingMask = [.width]; output.textContainer?.widthTracksTextView = true
        output.identifier = .init("Docklark.Compose.Output")
        let logs = NSScrollView(); logs.documentView = output; logs.hasVerticalScroller = true
        logs.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        status.font = .systemFont(ofSize: 11); status.isSelectable = true
        let actionBar = HorizontalBar(height: 32, overlayScrolling: true, row: actions)
        let root = NSStackView(views: [top, information, actionBar, list, logs, status])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 10
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: window!.contentView!, inset: 12)
        renderProjects()
    }
    func refresh() {
        guard current, cancelQuery == nil, cancelOperation == nil, let target = session?.resourceMonitorTarget else { updateControls(); return }
        do { specifications = try readSavedProjects(); configurationError = nil }
        catch { configurationError = toolText("项目记录无法读取，请修复后保存。", "Project records are unreadable. Repair them before saving.") }
        let ticket = epoch
        cancelQuery = RemoteToolExecutor.run(target: target, command: DockerComposeCommand.inventory, timeout: 25) { [weak self] result in
            guard let self, open, epoch == ticket else { return }
            cancelQuery = nil
            guard current else { updateControls(); return }
            do {
                inventory = try ComposeInventory.parse(result.get())
                renderProjects()
                status.stringValue = inventory?.cli == .dockerMissing ? toolText("此主机未安装 Docker。", "Docker is not installed on this host.")
                    : inventory?.daemonAvailable != true ? toolText("Docker 引擎不可用，请检查服务与 SSH 用户权限。", "Docker daemon unavailable. Check service and SSH user permissions.")
                    : inventory?.cli == .missing ? toolText("未找到 docker compose 或 docker-compose。", "Compose CLI was not found.")
                    : toolText("已刷新 · ", "Updated · ") + (inventory?.cli.command ?? "")
            } catch { status.stringValue = error.localizedDescription }
            if !operationNotice.isEmpty { status.stringValue += "\n" + operationNotice }
            if let configurationError { status.stringValue += "\n" + configurationError }
            updateControls()
        }
    }
    private func renderProjects() {
        let previous = selectedName
        let saved = specifications.map(\.name)
        let claimed = Set(saved.map { inventory?.actualProjectName($0) ?? $0 })
        let discovered = (inventory?.names ?? []).filter { !claimed.contains($0) }
        names = Array(Set(saved + discovered)).sorted()
        projects.removeAllItems(); projects.addItems(withTitles: names)
        if let previous, names.contains(previous) { projects.selectItem(withTitle: previous) }
        renderServices()
    }
    @objc private func projectChanged() { renderServices() }
    private func renderServices() {
        displayed = inventory?.services.filter { $0.project == selectedName.map { inventory?.actualProjectName($0) ?? $0 } } ?? []
        let previous = selectedService
        services.removeAllItems(); services.addItem(withTitle: toolText("全部服务", "All services"))
        services.addItems(withTitles: Array(Set(displayed.map(\.name).filter { !$0.isEmpty })).sorted())
        if let previous { services.selectItem(withTitle: previous) }
        table.reloadData()
        information.stringValue = selectedProject.map { $0.directory + "\n" + $0.files.joined(separator: "\n") }
            ?? toolText("选择或添加项目配置。已有容器会自动发现；配置路径缺失或含多个文件时，请在项目设置中核对。", "Select or add a project configuration. Existing containers are discovered; verify missing or multiple file paths in settings.")
        if let name = selectedName, let actual = inventory?.actualProjectName(name), actual != name {
            information.stringValue += "\n" + toolText("旧版 Compose 实际项目名：", "Legacy Compose project name: ") + actual
        }
        updateControls()
    }
    private func updateControls() {
        let ready = current && configurationError == nil && cancelOperation == nil && selectedProject != nil && inventory?.daemonAvailable == true && (inventory?.cli == .plugin || inventory?.cli == .standalone)
        actionButtons.values.forEach { $0.isEnabled = ready }
        cancelButton?.isEnabled = cancelOperation != nil
        projects.isEnabled = cancelOperation == nil; services.isEnabled = cancelOperation == nil
    }
    func run(_ action: ComposeAction) {
        guard current, cancelOperation == nil, let project = selectedProject, let cli = inventory?.cli, let target = session?.resourceMonitorTarget else { return }
        do {
            let command = try DockerComposeCommand.run(action, project: project, cli: cli, service: selectedService)
            if action.mutates {
                let alert = NSAlert(); alert.messageText = toolText("确认 Compose 操作", "Confirm Compose operation")
                alert.informativeText = endpoint + "\n" + (inventory?.actualProjectName(project.name) ?? project.name) + "\n" + command + "\n\n" + (action == .down ? toolText("Down 将停止并移除本项目容器及网络。", "Down stops and removes project containers and networks.") : toolText("操作会影响所选项目或服务。Up 可能创建依赖、构建或拉取镜像。", "This affects the selected project or services. Up may create dependencies, build or pull images."))
                alert.addButton(withTitle: action.rawValue); alert.addButton(withTitle: toolText("取消", "Cancel"))
                alert.beginSheetModal(for: window!) { [weak self] response in
                    guard let self, response == .alertFirstButtonReturn, current else { return }
                    execute(command, action: action, target: target, projectName: project.name)
                }
            } else { execute(command, action: action, target: target, projectName: project.name) }
        } catch { status.stringValue = error.localizedDescription }
    }
    private func execute(_ command: String, action: ComposeAction, target: RemoteMonitorTarget, projectName: String) {
        guard current, cancelOperation == nil, target.generation == generation else { return }
        cancelQuery?(); cancelQuery = nil; epoch = UUID(); let ticket = epoch
        outputBytes = Data(); output.string = ""; operationNotice = ""; lastOutputDisplay = .distantPast
        status.stringValue = action.rawValue + toolText(" 进行中…", " in progress…")
        cancelOperation = RemoteToolExecutor.run(target: target, command: command, timeout: action == .pull || action == .up ? 600 : 120, maximumBytes: 4 * 1024 * 1024, onOutput: { [weak self] data in
            guard let self, epoch == ticket else { return }
            outputBytes.append(data)
            if outputBytes.count > 512 * 1024 { outputBytes = Data(outputBytes.suffix(512 * 1024)) }
            if Date().timeIntervalSince(lastOutputDisplay) >= 0.1 { displayOutput() }
        }) { [weak self] result in
            guard let self, open, epoch == ticket else { return }
            cancelOperation = nil; displayOutput()
            switch result {
            case .success: operationNotice = projectName + " · " + action.rawValue + toolText(" 命令完成，退出码 0。", " finished with exit status 0.")
            case .failure(let error):
                if case .commandFailed(let code) = error { operationNotice = projectName + " · " + action.rawValue + toolText(" 失败，退出码 ", " failed with exit status ") + String(code) }
                else { operationNotice = projectName + " · " + action.rawValue + toolText(" 未完成，请核对最新状态。", " incomplete. Verify the current state.") + " " + error.localizedDescription }
            }
            status.stringValue = operationNotice
            updateControls(); refresh()
        }
        updateControls()
    }
    private func displayOutput() {
        lastOutputDisplay = Date()
        let text = String(decoding: outputBytes, as: UTF8.self).replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        output.string = text.replacingOccurrences(of: "\r", with: "\n")
        output.scrollToEndOfDocument(nil)
    }
    func configure(existing: ComposeProject? = nil, file: SFTPRemotePath? = nil, suggestedName: String? = nil) {
        guard current, configurationError == nil, cancelOperation == nil, let window else { return }
        let initial = file?.utf8
        let directoryValue = initial.map { ($0 as NSString).deletingLastPathComponent } ?? existing?.directory ?? "/"
        let folderName = (directoryValue as NSString).lastPathComponent.lowercased()
        let safeFolderName = String(folderName.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "-" })
        let initialName = initial != nil && ComposeProject.validName(safeFolderName) ? safeFolderName : "docklark-project"
        let name = NSTextField(string: existing?.name ?? suggestedName ?? initialName)
        let directory = NSTextField(string: directoryValue)
        let files = NSTextView(); files.isRichText = false; files.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        files.string = initial ?? existing?.files.joined(separator: "\n") ?? directoryValue + (directoryValue.hasSuffix("/") ? "" : "/") + "compose.yaml"
        let scroll = NSScrollView(); scroll.documentView = files; scroll.hasVerticalScroller = true
        scroll.heightAnchor.constraint(equalToConstant: 100).isActive = true
        let root = NSStackView(views: [label(toolText("项目名", "Project name")), name, label(toolText("工作目录", "Working directory")), directory, label(toolText("配置文件，每行一个绝对路径", "Configuration files, one absolute path per line")), scroll])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 7; root.frame.size = NSSize(width: 600, height: 260)
        for view in root.arrangedSubviews { view.widthAnchor.constraint(equalToConstant: 600).isActive = true }
        name.identifier = .init("Docklark.Compose.Name"); directory.identifier = .init("Docklark.Compose.Directory"); files.identifier = .init("Docklark.Compose.Files")
        let alert = NSAlert(); alert.messageText = toolText("Compose 项目配置", "Compose project configuration"); alert.accessoryView = root
        alert.addButton(withTitle: toolText("保存配置", "Save configuration")); alert.addButton(withTitle: toolText("取消", "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, current, response == .alertFirstButtonReturn else { return }
            do {
                let project = ComposeProject(name: name.stringValue, directory: directory.stringValue, files: files.string.components(separatedBy: .newlines).filter { !$0.isEmpty })
                try project.validate()
                specifications = try readSavedProjects()
                let actualName = inventory?.actualProjectName(project.name) ?? project.name
                let conflictingSaved = specifications.contains { other in
                    other.name != project.name && other.name != existing?.name && (inventory?.actualProjectName(other.name) ?? other.name) == actualName
                }
                let ambiguousDiscovered = existing == nil && actualName != project.name && inventory?.names.contains(actualName) == true && !specifications.contains(where: { $0.name == project.name })
                guard !conflictingSaved, !ambiguousDiscovered else { throw ConfigurationError(toolText("此名字会与已有 Compose 项目重合，请使用实际项目名或更换新名字。", "This name resolves to an existing Compose project. Use its actual name or choose a new name.")) }
                specifications.removeAll { $0.name == project.name || $0.name == existing?.name }
                specifications.append(project)
                let data = try JSONEncoder().encode(specifications); defaults.set(data, forKey: preferenceKey)
                renderProjects(); projects.selectItem(withTitle: project.name); renderServices(); refresh()
            } catch { status.stringValue = error.localizedDescription }
        }
    }
    private func readSavedProjects() throws -> [ComposeProject] {
        guard let data = defaults.data(forKey: preferenceKey) else { return [] }
        guard data.count <= 1024 * 1024 else { throw ResourceMonitorError.outputLimit }
        let projects = try JSONDecoder().decode([ComposeProject].self, from: data)
        guard projects.count <= 200, Set(projects.map(\.name)).count == projects.count else { throw ResourceMonitorError.invalidSample }
        try projects.forEach { try $0.validate() }
        return projects
    }
    private func forgetProject() {
        guard cancelOperation == nil, let name = selectedName else { return }
        do {
            specifications = try readSavedProjects()
            specifications.removeAll { $0.name == name }
            defaults.set(try JSONEncoder().encode(specifications), forKey: preferenceKey)
            renderProjects()
        } catch { status.stringValue = error.localizedDescription }
    }
    private func editFile() {
        guard current, let project = selectedProject, let endpoint = session?.sftpEndpoint else { return }
        let menu = NSMenu()
        for file in project.files {
            menu.addItem(ActionMenuItem(file) { [weak self] in
                guard let self, current else { return }
                let editor = SFTPTextEditorController(endpoint: endpoint, path: SFTPRemotePath(file), isCurrent: { [weak self] in self?.current == true })
                editor.presentRetained()
            })
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 10, y: window!.contentView!.bounds.height - 50), in: window!.contentView!)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { displayed.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let item = displayed[row]
        let value: String
        switch column?.identifier.rawValue {
        case "service": value = item.name
        case "container": value = item.container
        case "state": value = item.state
        case "image": value = item.image
        default: value = String(item.exitCode)
        }
        let label = NSTextField(labelWithString: value); label.font = .systemFont(ofSize: 12); return label
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelOperation == nil || confirm(toolText("取消当前 Compose 命令并关闭？", "Cancel Compose command and close?"), endpoint, accept: toolText("取消并关闭", "Cancel and close"))
    }
    func windowWillClose(_ notification: Notification) { open = false; epoch = UUID(); cancelQuery?(); cancelOperation?(); cancelQuery = nil; cancelOperation = nil; timer?.invalidate() }
}
