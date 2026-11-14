import AppKit
import MapKit
import SessionCore

enum ResourceDetailSection: String { case cpu = "CPU 与负载", memory = "内存", network = "网络接口", storage = "存储", processes = "进程", ip = "IP 位置" }

@MainActor
final class ResourceDetailCoordinator {
    static let shared = ResourceDetailCoordinator()
    private var controllers: [String: ResourceDetailController] = [:]
    func open(_ section: ResourceDetailSection, session: SSHSession) {
        let key = session.id.uuidString + section.rawValue
        if let old = controllers[key], old.generation == session.monitoringGeneration, old.isOpen { old.showWindow(nil); old.window?.makeKeyAndOrderFront(nil); return }
        controllers[key]?.close()
        let controller = ResourceDetailController(section: section, session: session); controllers[key] = controller
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class ResourceDetailController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let generation: UUID
    private(set) var isOpen = true
    private weak var session: SSHSession?
    private let section: ResourceDetailSection
    private let monitoring: SessionMonitoringService
    private let processes: ProcessSnapshotService
    private let content = ToolDocumentStack()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let filter = NSSearchField()
    private let table = NSTableView()
    private let scope = NSSegmentedControl(labels: ["接口", "本次连接趋势", "vnStat"], trackingMode: .selectOne, target: nil, action: nil)
    private let range = NSSegmentedControl(labels: ["1m", "5m", "15m"], trackingMode: .selectOne, target: nil, action: nil)
    private var entries: [RemoteProcessEntry] = []
    private var timer: Timer?
    private var cancel: (() -> Void)?
    private var task: Task<Void, Never>?
    private var processRevision = -1
    private let consumer = UUID()
    private var vnstat = "选择此页后读取远端已有的 vnStat 数据。"
    private var vnInterfaces: [VNStatInterface] = []
    private var renderedKey = ""
    private var fetchingVNStat = false
    private var publicIP = "尚未查询公网地址"
    private var ipDetails = "点击查询获取这条 SSH 连接的公网出口及位置信息。"
    private var coordinate: CLLocationCoordinate2D?
    private var current: Bool { isOpen && session?.monitoringGeneration == generation && session?.canOpenSFTP == true }
    init(section: ResourceDetailSection, session: SSHSession, monitoring: SessionMonitoringService = .shared, processes: ProcessSnapshotService = .shared) {
        self.section = section; self.session = session; self.monitoring = monitoring; self.processes = processes; generation = session.monitoringGeneration
        let size = section == .processes ? NSSize(width: 800, height: 650) : NSSize(width: 590, height: 680)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = section.rawValue + " · " + session.monitoringEndpointLabel; window.isReleasedWhenClosed = false; window.minSize = NSSize(width: 440, height: 420)
        super.init(window: window); window.delegate = self
        let target = NSTextField(labelWithString: session.displayName + " · " + session.monitoringEndpointLabel)
        target.font = .systemFont(ofSize: 12, weight: .semibold); target.isSelectable = true
        status.font = .systemFont(ofSize: 10); status.textColor = .secondaryLabelColor; status.isSelectable = true
        let close = ActionButton("关闭") { [weak self] in self?.close() }
        var views: [NSView] = [target]
        if section == .processes {
            filter.placeholderString = "PID、进程名或用户"; filter.delegate = self; filter.identifier = .init("Docklark.Resources.ProcessSearch")
            table.delegate = self; table.dataSource = self; table.rowHeight = 28; table.style = .fullWidth
            table.identifier = .init("Docklark.Resources.ProcessTable")
            for (key, title, width) in [("pid", "PID", 70.0), ("command", "进程 / 命令", 320.0), ("user", "用户", 110.0), ("cpu", "CPU %", 80.0), ("memory", "内存 RSS", 100.0)] {
                let column = NSTableColumn(identifier: .init(key)); column.title = title; column.width = width
                column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: key == "pid" || key == "command" || key == "user")
                table.addTableColumn(column)
            }
            table.sortDescriptors = [NSSortDescriptor(key: "cpu", ascending: false)]
            let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
            let details = ActionButton("进程详情…") { [weak self] in self?.processDetails() }
            let terminate = ActionButton("结束进程…") { [weak self] in self?.terminate() }
            views += [filter, scroll, NSStackView(views: [details, terminate, NSView()])]
        } else {
            if section == .network { scope.selectedSegment = 0; scope.target = self; scope.action = #selector(networkChanged); views.append(scope) }
            if section == .cpu || section == .network { range.selectedSegment = 1; range.target = self; range.action = #selector(refresh); views.append(range) }
            let scroll = NSScrollView(); scroll.documentView = content; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
            content.orientation = .vertical; content.alignment = .leading; content.spacing = 12
            content.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
            content.translatesAutoresizingMaskIntoConstraints = false; content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
            views.append(scroll)
        }
        views += [status, NSStackView(views: [NSView(), close])]
        let root = NSStackView(views: views); root.orientation = .vertical; root.alignment = .leading; root.spacing = 10; root.distribution = .fill
        for child in root.arrangedSubviews { child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        pin(root, to: window.contentView!, inset: 16); window.center()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: SessionMonitoringService.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: ProcessSnapshotService.changed, object: processes)
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    private func add(_ view: NSView) { content.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -8).isActive = true }
    private func text(_ value: String) -> NSTextField { let field = NSTextField(wrappingLabelWithString: value); field.font = .systemFont(ofSize: 12); field.isSelectable = true; return field }
    @objc private func networkChanged() { if scope.selectedSegment == 2 { fetchVNStat() }; refresh() }
    @objc func refresh() {
        guard let session else { status.stringValue = "原连接已关闭，请从新的连接重新打开详情。"; timer?.invalidate(); cancel?(); task?.cancel(); processes.release(consumer); return }
        guard current else { status.stringValue = "原连接已断开或重连，请从当前连接重新打开详情。"; cancel?(); task?.cancel(); processes.release(consumer); return }
        let p = monitoring.presentation(for: session)
        status.stringValue = (p.isStale ? "数据已过期 · " : "") + (p.collectionError ?? p.updatedAt.map { "更新于 " + $0.formatted(date: .omitted, time: .standard) } ?? "等待采样")
        if section == .processes {
            guard window?.isVisible == true, window?.isMiniaturized == false else { processes.release(consumer); return }
            processes.observe(session, consumer: consumer)
            let snapshot = processes.snapshot(for: session)
            guard snapshot.revision != processRevision else { return }; processRevision = snapshot.revision
            renderProcesses(); return
        }
        let key = section == .ip ? publicIP + ipDetails : String(p.updatedAt?.timeIntervalSince1970 ?? 0) + String(p.filesystemUpdatedAt?.timeIntervalSince1970 ?? 0) + String(scope.selectedSegment) + String(range.selectedSegment) + vnstat + (p.collectionError ?? "")
        guard key != renderedKey else { return }; renderedKey = key
        content.arrangedSubviews.forEach { content.removeArrangedSubview($0); $0.removeFromSuperview() }
        guard let sample = p.sample else { add(text("等待资源采样，连接或采集失败时不会用零替代。")); return }
        switch section {
        case .cpu:
            add(text((sample.cpuModel ?? "CPU 型号未提供") + "\n" + String(sample.cpuCount) + " 核 · " + MetricFormat.percent(p.cpuPercent) + " · " + (sample.temperatureCelsius.map { String(format: "%.1f °C", $0) } ?? "温度不支持")))
            let cores = CoreUsageView(); cores.cores = p.perCorePercent.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { ($0.key, $0.value) }; add(cores)
            let trend = MetricTrendView(frame: .zero); trend.minutes = [1.0, 5, 15][range.selectedSegment]; trend.points = p.history.points; add(trend)
            let load = LoadTrendView(); load.minutes = [1.0, 5, 15][range.selectedSegment]; load.points = p.history.points; add(load)
            add(text("负载 1/5/15 分钟：" + sample.load.map { String(format: "%.2f", $0) }.joined(separator: " / ") + "\n" + sample.uptimeLabel))
        case .memory:
            let view = MemoryOverviewView(frame: .zero); view.update(sample); add(view)
            add(text("物理内存 " + MetricFormat.bytes(sample.memoryTotalKiB * 1024) + "\n实际空闲 " + (sample.memoryFreeKiB.map { MetricFormat.bytes($0 * 1024) } ?? "不支持") + "\n原始缓存 " + (sample.memoryCacheKiB.map { MetricFormat.bytes($0 * 1024) } ?? "不支持")))
        case .storage:
            for disk in sample.filesystems {
                add(ResourceMetricCard(disk.mount, symbol: "internaldrive", views: [StorageOverviewView(disk, presentation: p)], accent: .systemGreen))
            }
            if sample.filesystems.isEmpty { add(text("未采集到挂载点数据。")) }
            if let error = p.filesystemError { add(text("容量采集失败：" + error)) }
        case .network:
            if scope.selectedSegment == 2 { if !vnInterfaces.isEmpty { add(VNStatHistoryView(vnInterfaces)) } else { add(text(vnstat)) }; add(ActionButton("重新读取 vnStat") { [weak self] in self?.fetchVNStat() }); break }
            for interface in sample.networkInterfaces {
                let view = NetworkOverviewView(frame: .zero); view.update(interface, rate: p.networkRates[interface.name])
                add(ResourceMetricCard(interface.name, symbol: "network", views: [view], accent: .systemOrange))
                if scope.selectedSegment == 1 {
                    let chart = MetricTrendView(frame: .zero); chart.network = true; chart.interfaceName = interface.name
                    chart.minutes = [1.0, 5, 15][range.selectedSegment]; chart.points = p.networkHistory[interface.name]?.points ?? []; add(chart)
                }
            }
            add(text("速率来自相邻采样；累计值为当前系统计数。本次连接趋势不等同于长期流量账单。"))
        case .ip:
            add(text(publicIP + "\n\n" + ipDetails))
            if let coordinate {
                let map = MKMapView(); map.mapType = .standard
                map.setRegion(MKCoordinateRegion(center: coordinate, latitudinalMeters: 160000, longitudinalMeters: 160000), animated: false)
                let pin = MKPointAnnotation(); pin.coordinate = coordinate; pin.title = publicIP; map.addAnnotation(pin)
                map.heightAnchor.constraint(equalToConstant: 270).isActive = true; add(map)
            }
            add(ActionButton("查询公网 IP 与位置") { [weak self] in self?.fetchIP() })
            add(text("点击后从远端向 ipify 查询出口；不可用时使用 IPIP.NET 的 HTTPS 服务，再向 ipwho.is 查询地图位置。地理位置仅为 IP 库估计。"))
        case .processes: break
        }
    }
    func controlTextDidChange(_ notification: Notification) { renderProcesses() }
    private func renderProcesses() {
        guard let session else { return }
        let old = entries.indices.contains(table.selectedRow) ? entries[table.selectedRow].pid : nil
        let needle = filter.stringValue
        entries = processes.snapshot(for: session).entries.filter { needle.isEmpty || String($0.pid).contains(needle) || $0.command.localizedCaseInsensitiveContains(needle) || $0.user.localizedCaseInsensitiveContains(needle) }
        let sort = table.sortDescriptors.first, ascending = sort?.ascending ?? false, key = sort?.key ?? "cpu"
        entries.sort { a, b in
            if key == "cpu", a.cpu == b.cpu { return a.pid < b.pid }
            if key == "memory", a.memoryKiB == b.memoryKiB { return a.pid < b.pid }
            switch key {
            case "pid": return ascending ? a.pid < b.pid : a.pid > b.pid
            case "command": return ascending ? a.command < b.command : a.command > b.command
            case "user": return ascending ? a.user < b.user : a.user > b.user
            case "memory": return ascending ? a.memoryKiB < b.memoryKiB : a.memoryKiB > b.memoryKiB
            default: return ascending ? a.cpu < b.cpu : a.cpu > b.cpu
            }
        }
        table.reloadData()
        if let old, let index = entries.firstIndex(where: { $0.pid == old }) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        let snapshot = processes.snapshot(for: session)
        status.stringValue = (snapshot.error ?? "\(entries.count) 个进程 · CPU 为 ps 口径，内存为 RSS") + (snapshot.updatedAt.map { " · " + $0.formatted(date: .omitted, time: .standard) } ?? "")
    }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { renderProcesses() }
    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row], value: String
        switch column?.identifier.rawValue {
        case "pid": value = String(entry.pid)
        case "command": value = entry.command
        case "user": value = entry.user
        case "memory": value = MetricFormat.bytes(entry.memoryKiB * 1024)
        default: value = String(format: "%.1f", entry.cpu)
        }
        let field = NSTextField(labelWithString: value); field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); field.lineBreakMode = .byTruncatingMiddle; field.toolTip = value; return field
    }
    private func processDetails() {
        guard entries.indices.contains(table.selectedRow) else { return }; let entry = entries[table.selectedRow]
        message("进程详情", "PID \(entry.pid) · \(entry.user)\nCPU \(entry.cpu)% · RSS " + MetricFormat.bytes(entry.memoryKiB * 1024) + "\n\n" + entry.command)
    }
    private func terminate() {
        guard current, entries.indices.contains(table.selectedRow), let target = session?.resourceMonitorTarget else { return }
        let entry = entries[table.selectedRow]; guard entry.pid > 1, confirm("结束进程？", target.endpointLabel + "\nPID \(entry.pid)\n" + entry.command, accept: "发送 SIGTERM"), current else { return }
        do {
            cancel = RemoteToolExecutor.run(target: target, command: try RemoteToolCommand.terminate(entry)) { [weak self] result in
                guard let self, current else { return }; cancel = nil
                switch result { case .success: status.stringValue = "已发送 SIGTERM，请等待进程列表刷新核对。"; case .failure(let error): status.stringValue = error.localizedDescription }
            }
        } catch { status.stringValue = error.localizedDescription }
    }
    private func fetchVNStat() {
        guard current, !fetchingVNStat, let target = session?.resourceMonitorTarget else { return }; fetchingVNStat = true
        vnstat = "正在读取远端已有 vnStat…"; vnInterfaces = []; refresh()
        cancel = RemoteToolExecutor.run(target: target, command: "PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH; if command -v vnstat >/dev/null 2>&1; then vnstat --json; else printf 'VNSTAT_NOT_INSTALLED'; fi", maximumBytes: 1024 * 1024) { [weak self] result in
            guard let self, current else { return }; fetchingVNStat = false; cancel = nil
            switch result {
            case .success(let data):
                let value = String(decoding: data, as: UTF8.self)
                if value.contains("VNSTAT_NOT_INSTALLED") { vnstat = "此主机未安装 vnStat，无法读取长期流量。本次连接的实时趋势可在上一页查看。"; vnInterfaces = [] }
                else { do { vnInterfaces = try VNStatInterface.parse(data); vnstat = "已读取 \(vnInterfaces.count) 个网卡的 vnStat 数据" } catch { vnstat = "vnStat 数据格式无法识别：" + error.localizedDescription; vnInterfaces = [] } }
            case .failure(let error): vnstat = error.localizedDescription
            }
            refresh()
        }
    }
    private func fetchIP() {
        guard current, task == nil, let target = session?.resourceMonitorTarget else { return }
        publicIP = "正在查询…"; ipDetails = "正在读取公网出口及位置…"; coordinate = nil; refresh()
        task = Task { [weak self] in
            guard let self else { return }
            var fallbackSummary: String?
            do {
                let data: Data = try await withCheckedThrowingContinuation { continuation in
                    cancel = RemoteToolExecutor.run(target: target, command: "PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH; if ip=$(curl -fsS --max-time 4 https://api.ipify.org 2>/dev/null); then printf '%s' \"$ip\"; else curl -fsS --max-time 4 https://myip.ipip.net; fi", timeout: 11, maximumBytes: 4096) { continuation.resume(with: $0.mapError { $0 as Error }) }
                }
                guard current, !Task.isCancelled else { return }
                let observation = try PublicIPObservation.decode(data), ip = observation.address
                fallbackSummary = observation.locationSummary.map { "IPIP.NET 查询结果：\n" + $0 }
                guard let url = URL(string: "https://ipwho.is/" + ip) else { throw ResourceMonitorError.invalidSample }
                publicIP = ip
                var request = URLRequest(url: url); request.timeoutInterval = 8
                let (json, _) = try await URLSession.shared.data(for: request)
                guard json.count < 65536, let object = try JSONSerialization.jsonObject(with: json) as? [String: Any], object["success"] as? Bool == true else { throw ResourceMonitorError.invalidSample }
                guard current, !Task.isCancelled else { return }
                ipDetails = ["国家：" + (object["country"] as? String ?? "未知"), "地区：" + (object["region"] as? String ?? "未知"), "城市：" + (object["city"] as? String ?? "未知"), "网络：" + ((object["connection"] as? [String: Any])?["isp"] as? String ?? "未知")].joined(separator: "\n")
                if let lat = object["latitude"] as? Double, let lon = object["longitude"] as? Double, (-90...90).contains(lat), (-180...180).contains(lon) { coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon) }
            } catch { if current { if publicIP == "正在查询…" { publicIP = "公网 IP 暂不可用" }; ipDetails = fallbackSummary.map { $0 + "\n\n地图位置暂不可用：" + error.localizedDescription } ?? "查询不可用：" + error.localizedDescription } }
            cancel = nil; task = nil; refresh()
        }
    }
    func windowWillClose(_ notification: Notification) { isOpen = false; timer?.invalidate(); cancel?(); task?.cancel(); processes.release(consumer); NotificationCenter.default.removeObserver(self) }
}
