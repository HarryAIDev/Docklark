import AppKit
import SessionCore

@MainActor
final class CatalogStore {
    let file: CatalogFile
    private(set) var value = Catalog()
    private(set) var loadError: String?
    private var fileLock: CatalogLock?
    var onChange: (() -> Void)?
    init(url: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        file = CatalogFile(url: url ?? support.appendingPathComponent("XShellMac/catalog.json"))
        do {
            fileLock = try CatalogLock(url: file.url.deletingLastPathComponent().appendingPathComponent("catalog.lock"))
            value = try file.load()
        } catch { loadError = error.localizedDescription }
    }
    func modify(_ body: (inout Catalog) -> Void) {
        guard loadError == nil else {
            message("配置为只读状态", "\(loadError ?? "")\n请先备份并修复：\(file.url.path)"); return
        }
        var next = value; body(&next)
        do { try file.save(next); value = next; onChange?() }
        catch { message("保存失败，原配置保持不变", error.localizedDescription) }
    }
    func upsert(_ profile: ConnectionProfile) {
        modify { catalog in
            if let i = catalog.connections.firstIndex(where: { $0.id == profile.id }) { catalog.connections[i] = profile }
            else { catalog.connections.append(profile) }
        }
    }
    func upsert(_ command: QuickCommand) {
        modify { catalog in
            if let i = catalog.commands.firstIndex(where: { $0.id == command.id }) { catalog.commands[i] = command }
            else { catalog.commands.append(command) }
        }
    }
}

@MainActor
func editConnection(_ existing: ConnectionProfile? = nil) -> ConnectionProfile? {
    let current = existing ?? ConnectionProfile()
    let name = NSTextField(string: current.name), host = NSTextField(string: current.host)
    let port = NSTextField(string: String(current.port)), user = NSTextField(string: current.username)
    let group = NSTextField(string: current.group), key = NSTextField(string: current.identityFile)
    key.isEditable = false; key.placeholderString = "未选择；密码/验证码在终端中输入"
    let kind = NSPopUpButton(frame: .zero, pullsDown: false)
    kind.addItems(withTitles: ConnectionKind.allCases.map(\.title))
    kind.selectItem(at: ConnectionKind.allCases.firstIndex(of: current.kind) ?? 0)
    let favorite = NSButton(checkboxWithTitle: "显示在顶部收藏栏", target: nil, action: nil)
    favorite.state = current.favorite ? .on : .off
    let pick = ActionButton("选择私钥") {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true; panel.message = "只保存路径，不保存私钥内容。"
        if panel.runModal() == .OK, let url = panel.url { key.stringValue = url.path }
    }
    let clear = ActionButton("清除") { key.stringValue = "" }
    let keys = NSStackView(views: [key, pick, clear]); keys.orientation = .horizontal; keys.spacing = 5
    let grid = NSGridView(views: [
        [label("名称"), name], [label("方式"), kind], [label("主机"), host], [label("端口"), port],
        [label("用户名"), user], [label("分组"), group], [label("私钥"), keys], [label("收藏"), favorite]
    ])
    grid.rowSpacing = 8; grid.columnSpacing = 12; grid.column(at: 0).xPlacement = .trailing
    grid.frame = NSRect(x: 0, y: 0, width: 540, height: 280)
    name.widthAnchor.constraint(greaterThanOrEqualToConstant: 390).isActive = true
    let alert = NSAlert(); alert.messageText = existing == nil ? "新建连接" : "编辑连接"
    alert.informativeText = "JumpServer 填 SSH 入口；登录后仍使用原有资产菜单。这里只保存连接资料，不保存密码。"
    alert.accessoryView = grid; alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
    while alert.runModal() == .alertFirstButtonReturn {
        do {
            let config = try SSHLaunchConfiguration(host: host.stringValue, port: port.stringValue,
                                                    username: user.stringValue, identityFile: key.stringValue)
            let next = ConnectionProfile(id: current.id, name: name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                kind: ConnectionKind.allCases[max(0, kind.indexOfSelectedItem)], host: config.host, port: config.port,
                username: config.username, identityFile: config.identityFile ?? "", group: group.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                favorite: favorite.state == .on)
            try next.validate(); return next
        } catch { message("请检查连接资料", error.localizedDescription) }
    }
    return nil
}

@MainActor
func editCommand(_ existing: QuickCommand? = nil) -> QuickCommand? {
    let current = existing ?? QuickCommand()
    let name = NSTextField(string: current.name), group = NSTextField(string: current.group)
    let mode = NSPopUpButton(frame: .zero, pullsDown: false)
    mode.addItems(withTitles: CommandMode.allCases.map(\.title)); mode.selectItem(at: CommandMode.allCases.firstIndex(of: current.mode) ?? 0)
    let danger = NSButton(checkboxWithTitle: "危险操作：每次发送前再次确认", target: nil, action: nil)
    danger.state = current.dangerous ? .on : .off
    let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 150))
    text.isRichText = false; text.isAutomaticQuoteSubstitutionEnabled = false
    text.isAutomaticDashSubstitutionEnabled = false; text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    text.string = current.text
    let scroll = NSScrollView(frame: text.frame); scroll.hasVerticalScroller = true; scroll.documentView = text; scroll.borderType = .bezelBorder
    let grid = NSGridView(views: [[label("名称"), name], [label("分组"), group], [label("发送方式"), mode], [label("保护"), danger]])
    grid.columnSpacing = 10; grid.rowSpacing = 8
    let stack = NSStackView(views: [grid, scroll]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
    stack.frame = NSRect(x: 0, y: 0, width: 540, height: 290)
    scroll.widthAnchor.constraint(equalToConstant: 540).isActive = true; scroll.heightAnchor.constraint(equalToConstant: 150).isActive = true
    name.widthAnchor.constraint(greaterThanOrEqualToConstant: 380).isActive = true
    let alert = NSAlert(); alert.messageText = existing == nil ? "新建快捷命令" : "编辑快捷命令"
    alert.informativeText = "命令保存在本机。不要放入密码、私钥或动态验证码。默认先预览；发送不回车仅允许单行。"
    alert.accessoryView = stack; alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
    while alert.runModal() == .alertFirstButtonReturn {
        let value = QuickCommand(id: current.id, name: name.stringValue, group: group.stringValue, text: text.string,
                                 mode: CommandMode.allCases[max(0, mode.indexOfSelectedItem)], dangerous: danger.state == .on)
        do { try value.validate(); return value } catch { message("命令配置无效", error.localizedDescription) }
    }
    return nil
}
