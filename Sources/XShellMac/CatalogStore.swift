import AppKit
import SessionCore

@MainActor
final class CatalogStore {
    static let changed = Notification.Name("Docklark.CatalogChanged")
    let file: CatalogFile
    private let passwords: any PasswordVault
    private(set) var value = Catalog()
    private(set) var loadError: String?
    private(set) var lockedByAnotherInstance = false
    private var fileLock: CatalogLock?
    var onChange: (() -> Void)?
    // Injectable reporting/credential storage keeps unit tests out of the real login keychain.
    var reportError: (String, String) -> Void = { message($0, $1) }
    init(url: URL? = nil, passwords: any PasswordVault = KeychainPasswords()) {
        self.passwords = passwords
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        // Keep the existing directory so upgrading does not discard saved connections.
        file = CatalogFile(url: url ?? support.appendingPathComponent("XShellMac/catalog.json"))
        do {
            fileLock = try CatalogLock(url: file.url.deletingLastPathComponent().appendingPathComponent("catalog.lock"))
            value = try file.load()
        } catch {
            lockedByAnotherInstance = (error as? CatalogLockError) == .alreadyInUse
            loadError = error.localizedDescription
        }
    }
    private func canWrite() -> Bool {
        guard loadError == nil else {
            reportError("配置为只读状态", "\(loadError ?? "")\n请先备份并修复：\(file.url.path)"); return false
        }
        return true
    }
    private func retainConnectionFolders(_ catalog: inout Catalog) {
        var folders = Set(catalog.connectionFolders)
        for connection in catalog.connections {
            // Preserve legacy labels as-is; only materialize valid directory paths.
            if (try? ConnectionFolder.validate(connection.group)) != nil {
                folders.formUnion(ConnectionFolder.ancestors(of: connection.group))
            }
        }
        catalog.connectionFolders = folders.sorted()
    }
    private func didSave(_ next: Catalog) {
        let previous = value
        value = next
        // Delete only credentials whose connection was removed, changed endpoint, or left password mode.
        let retained = Set(next.connections.filter { $0.authenticationMethod == .password }.map(\.credentialAccount))
        for old in previous.connections where old.authenticationMethod == .password && !retained.contains(old.credentialAccount) {
            do { try passwords.remove(account: old.credentialAccount) }
            catch { reportError("连接已保存，但旧密码清理失败", error.localizedDescription) }
        }
        NotificationCenter.default.post(name: Self.changed, object: self)
        onChange?()
    }
    @discardableResult
    func modify(_ body: (inout Catalog) -> Void) -> Bool {
        guard canWrite() else { return false }
        var next = value; body(&next); retainConnectionFolders(&next)
        do { try file.save(next); didSave(next); return true }
        catch { reportError("保存失败，原配置保持不变", error.localizedDescription); return false }
    }
    @discardableResult
    func upsert(_ edit: ConnectionEdit) -> Bool {
        guard canWrite() else { return false }
        let profile = edit.profile
        var next = value
        if let i = next.connections.firstIndex(where: { $0.id == profile.id }) { next.connections[i] = profile }
        else { next.connections.append(profile) }
        retainConnectionFolders(&next)
        do {
            try next.validate()
            var previousPassword: String?
            let changesPassword = profile.authenticationMethod == .password && edit.password != nil
            if profile.authenticationMethod == .password {
                previousPassword = try passwords.password(account: profile.credentialAccount)
                if let password = edit.password {
                    try SSHPasswordPolicy.validate(password)
                    try passwords.save(password, account: profile.credentialAccount)
                } else if previousPassword == nil {
                    throw ConfigurationError("该连接没有已保存的密码，请编辑连接并输入密码。")
                }
            }
            do { try file.save(next) }
            catch {
                if changesPassword {
                    do {
                        if let previousPassword { try passwords.save(previousPassword, account: profile.credentialAccount) }
                        else { try passwords.remove(account: profile.credentialAccount) }
                    } catch {
                        reportError("配置保存失败，密码回滚也未完成", "原连接配置未更新；请重新编辑连接并设置密码。\n\(error.localizedDescription)")
                        return false
                    }
                }
                throw error
            }
            didSave(next); return true
        } catch { reportError("连接未保存", error.localizedDescription); return false }
    }
    @discardableResult
    func upsert(_ profile: ConnectionProfile) -> Bool {
        modify { catalog in
            if let i = catalog.connections.firstIndex(where: { $0.id == profile.id }) { catalog.connections[i] = profile }
            else { catalog.connections.append(profile) }
        }
    }
    @discardableResult
    func upsert(_ command: QuickCommand) -> Bool {
        modify { catalog in
            if let i = catalog.commands.firstIndex(where: { $0.id == command.id }) { catalog.commands[i] = command }
            else { catalog.commands.append(command) }
        }
    }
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
