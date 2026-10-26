import AppKit
import SessionCore

@MainActor
enum ConnectionBehaviorEditor {
    static func edit(_ profile: ConnectionProfile, catalog: CatalogStore, configuration: WorkbenchStore) {
        let form = WorkbenchForm(title: profile.name + " · " + toolText("连接行为", "Connection behavior"), size: NSSize(width: 780, height: 680))
        var settings = profile.workbench ?? ConnectionWorkbenchSettings()
        let reconnect = NSButton(checkboxWithTitle: toolText("异常断线后重试（最多 3 次）", "Retry unexpected disconnects (up to 3 attempts)"), target: nil, action: nil)
        let logging = NSButton(checkboxWithTitle: toolText("认证完成后开始会话记录", "Start transcript after authentication"), target: nil, action: nil)
        let timestamps = NSButton(checkboxWithTitle: toolText("日志包含时间戳", "Include timestamps"), target: nil, action: nil)
        reconnect.state = settings.autoReconnect == true ? .on : .off; logging.state = settings.logOnConnect == true ? .on : .off
        timestamps.state = settings.logTimestamps == false ? .off : .on
        form.body.addArrangedSubview(label("\(profile.username)@\(profile.host):\(profile.port)"))
        form.body.addArrangedSubview(reconnect); form.body.addArrangedSubview(logging); form.body.addArrangedSubview(timestamps)
        let highlighter = NSPopUpButton(); highlighter.addItem(withTitle: toolText("继承全局", "Use global"))
        for set in configuration.value.highlightSets { highlighter.addItem(withTitle: set.name); highlighter.lastItem?.representedObject = set.id }
        if let item = highlighter.itemArray.first(where: { $0.representedObject as? UUID == settings.highlightSetID }) { highlighter.select(item) }
        let group = NSPopUpButton(); group.addItem(withTitle: toolText("保持手动选择", "Keep manual selection"))
        for name in catalog.value.allCommandGroups { group.addItem(withTitle: CommandGroup.displayName(name)); group.lastItem?.representedObject = name }
        if let item = group.itemArray.first(where: { $0.representedObject as? String == settings.commandGroup }) { group.select(item) }
        form.addRow(toolText("高亮规则", "Highlights"), highlighter); form.addRow(toolText("快捷命令组", "Command group"), group)
        var hops = settings.jumpHosts ?? []
        let hopPicker = NSPopUpButton(), candidates = NSPopUpButton()
        for item in catalog.value.connections where item.id != profile.id { candidates.addItem(withTitle: item.name + " · " + item.host); candidates.lastItem?.representedObject = item.id }
        func reload(_ index: Int = 0) {
            hopPicker.removeAllItems()
            hopPicker.addItems(withTitles: hops.enumerated().map { offset, id in "\(offset + 1). " + (catalog.value.connections.first { $0.id == id }?.name ?? toolText("已删除", "Removed")) })
            if !hops.isEmpty { hopPicker.selectItem(at: min(index, hops.count - 1)) }
        }
        reload(); form.addRow(toolText("跳板（依次）", "Jump hosts (in order)"), hopPicker)
        form.addRow(toolText("选择跳板", "Choose jump host"), candidates)
        let add = ActionButton(toolText("添加", "Add")) { if let id = candidates.selectedItem?.representedObject as? UUID, !hops.contains(id), hops.count < 7 { hops.append(id); reload(hops.count - 1) } }
        let remove = ActionButton(toolText("移除", "Remove")) { let index = hopPicker.indexOfSelectedItem; if hops.indices.contains(index) { hops.remove(at: index); reload() } }
        let up = ActionButton("↑") { let index = hopPicker.indexOfSelectedItem; if index > 0 { hops.swapAt(index, index - 1); reload(index - 1) } }
        let down = ActionButton("↓") { let index = hopPicker.indexOfSelectedItem; if index >= 0, index + 1 < hops.count { hops.swapAt(index, index + 1); reload(index + 1) } }
        form.body.addArrangedSubview(NSStackView(views: [add, remove, up, down]))
        form.body.addArrangedSubview(NSTextField(wrappingLabelWithString: toolText("跳板使用各自保存的认证资料。菜单型堡垒机请使用步骤流程；终端菜单或嵌套 ssh 不会自动改变文件和监控目标。保存后在下次连接生效。", "Each jump uses its own saved authentication. Use workflows for menu-based gateways. Menus and nested ssh do not change file or monitoring targets. Changes take effect on the next connection.")))
        form.validate = {
            settings.autoReconnect = reconnect.state == .on; settings.logOnConnect = logging.state == .on; settings.logTimestamps = timestamps.state == .on
            settings.highlightSetID = highlighter.selectedItem?.representedObject as? UUID; settings.commandGroup = group.selectedItem?.representedObject as? String
            settings.jumpHosts = hops.isEmpty ? nil : hops
            var next = profile; next.workbench = settings
            var candidate = catalog.value; if let index = candidate.connections.firstIndex(where: { $0.id == profile.id }) { candidate.connections[index] = next }
            _ = try ConnectionRoute.resolve(next, catalog: candidate)
        }
        guard form.run() else { return }
        catalog.modify { value in if let index = value.connections.firstIndex(where: { $0.id == profile.id }) { value.connections[index].workbench = settings } }
    }

    static func batch(_ ids: Set<UUID>, catalog: CatalogStore) {
        let profiles = catalog.value.connections.filter { ids.contains($0.id) }
        guard !profiles.isEmpty else { return }
        let form = WorkbenchForm(title: toolText("批量修改连接", "Batch edit connections"), size: NSSize(width: 740, height: 560))
        form.body.addArrangedSubview(NSTextField(wrappingLabelWithString: toolText("只修改勾选的字段。正在运行的会话保持当前配置。", "Only checked fields change. Running sessions keep their current configuration.")))
        let useGroup = NSButton(checkboxWithTitle: toolText("目录", "Folder"), target: nil, action: nil), group = NSTextField(string: profiles[0].group)
        let useFavorite = NSButton(checkboxWithTitle: toolText("收藏", "Favorite"), target: nil, action: nil), favorite = NSButton(checkboxWithTitle: toolText("显示在收藏栏", "Show in favorites"), target: nil, action: nil)
        let usePalette = NSButton(checkboxWithTitle: toolText("配色", "Palette"), target: nil, action: nil), palette = NSPopUpButton()
        palette.addItem(withTitle: toolText("继承全局", "Use global")); for choice in TerminalColorSettings.shared.choices { palette.addItem(withTitle: choice.title); palette.lastItem?.representedObject = choice.id }
        let useAlive = NSButton(checkboxWithTitle: toolText("保持活动", "Keep alive"), target: nil, action: nil), alive = NSTextField(string: "30")
        let useCompression = NSButton(checkboxWithTitle: toolText("压缩", "Compression"), target: nil, action: nil), compression = NSButton(checkboxWithTitle: toolText("启用", "Enable"), target: nil, action: nil)
        for row in [[useGroup, group], [useFavorite, favorite], [usePalette, palette], [useAlive, alive], [useCompression, compression]] {
            let stack = NSStackView(views: row); stack.spacing = 12; form.body.addArrangedSubview(stack)
            stack.widthAnchor.constraint(equalTo: form.body.widthAnchor).isActive = true
        }
        let targets = NSTextView(); targets.isEditable = false; targets.string = profiles.map { $0.name + " · " + $0.host }.joined(separator: "\n"); form.addText(targets)
        var change = ConnectionBatchChange()
        form.validate = {
            change = ConnectionBatchChange()
            if useGroup.state == .on { change.group = group.stringValue }
            if useFavorite.state == .on { change.favorite = favorite.state == .on }
            if usePalette.state == .on { change.paletteID = palette.selectedItem?.representedObject as? String ?? "" }
            if useAlive.state == .on { guard let value = Int(alive.stringValue) else { throw ConfigurationError("无效保持活动间隔 / Invalid interval") }; change.keepAliveInterval = value }
            if useCompression.state == .on { change.compression = compression.state == .on }
            for var profile in profiles { try change.apply(to: &profile) }
        }
        guard form.run(), confirm(toolText("确认批量修改", "Confirm batch changes"), targets.string + "\n\n" + toolText("将更新勾选的字段。", "Checked fields will be updated."), accept: toolText("应用", "Apply")) else { return }
        catalog.modify { value in for index in value.connections.indices where ids.contains(value.connections[index].id) { try change.apply(to: &value.connections[index]) } }
    }
}
