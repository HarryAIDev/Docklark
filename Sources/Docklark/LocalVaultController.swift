import AppKit
import SessionCore
import CSafeFiles
import Darwin

@MainActor
final class LocalVaultController {
    static let shared = LocalVaultController()
    static let willLock = Notification.Name("Docklark.CredentialVaultWillLock")
    static let didLock = Notification.Name("Docklark.CredentialVaultDidLock")
    private weak var store: CatalogStore?
    private var operation: Task<Void, Error>?
    private var lockEpoch = UUID()
    private var locking = false
    private var observers: [NSObjectProtocol] = []
    private var activePrompt: NSAlert?
    private let vault: LocalCredentialVault
    private let source: any LegacyCredentialSource
    private let permitsMigration: Bool
    var requestMasterPassword: ((Bool) -> String?)?
    var requestPrivateKeyPassword: ((String) -> String?)?
    // Shipping migration release: the later release sets this false and removes SystemLegacyCredentialSource.
    static let permitsLegacyMigration = LegacyCredentialSources.enabled
    init(vault: LocalCredentialVault = .shared, source: any LegacyCredentialSource = LegacyCredentialSources.production(), permitsMigration: Bool = permitsLegacyMigration) {
        self.vault = vault; self.source = source; self.permitsMigration = permitsMigration
    }
    var isRunning: Bool { operation != nil }
    var isSavingCredentials: Bool { store?.isSavingCredentials == true }
    func configure(store: CatalogStore) {
        guard vault !== LocalCredentialVault.shared || ApplicationStartup.ownsDataDirectory else { return }
        self.store = store
        guard vault === LocalCredentialVault.shared else { return }
        SSHKeySecretStorageRegistry.install(LocalSSHKeyStorage(vault: vault))
        guard observers.isEmpty else { return }
        let action: @Sendable (Notification) -> Void = { _ in Task { @MainActor in LocalVaultController.shared.lock() } }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: action))
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: action))
    }
    func ensureUnlocked(forRestore: Bool = false) async throws {
        guard !locking else { throw LocalVaultError.locked }
        if let operation { try await operation.value; return }
        guard store != nil else { throw LocalVaultError.locked } // Tests/previews never open the user's vault or Keychain.
        if vault.isUnlocked {
            let state = try vault.snapshotSync(requireComplete: false)
            if state.pendingImport != nil, store?.isSavingCredentials == true { throw LocalVaultError.conflict }
            if state.migrationComplete, state.pendingImport == nil { return }
        }
        let epoch = lockEpoch
        let task = Task { try await self.open(epoch: epoch, forRestore: forRestore) }; operation = task
        defer { operation = nil }
        try await task.value
    }
    private func open(epoch: UUID, forRestore: Bool) async throws {
        guard let store, store.loadError == nil else { throw LocalVaultError.locked }
        let dataDirectory = store.file.url.deletingLastPathComponent(), keyRoot = dataDirectory.appendingPathComponent("Keys")
        if !vault.exists {
            let libraryHasKeys = !(try SSHKeyLibrary(directory: keyRoot).records()).isEmpty
            let legacyExists = !store.value.connections.isEmpty || store.value.commands.contains { $0.secretReference != nil }
                || FileManager.default.fileExists(atPath: dataDirectory.appendingPathComponent("AI/providers.json").path)
                || libraryHasKeys
            guard permitsMigration || !legacyExists || forRestore else { throw LocalVaultError.notMigrated }
            let value = requestMasterPassword.map { $0(true) } ?? askPassword(create: true)
            guard let password = value else { throw CancellationError() }
            try await vault.create(password: password, completed: forRestore || !permitsMigration)
        } else if !vault.isUnlocked {
            while true {
                guard epoch == lockEpoch, !Task.isCancelled else { throw LocalVaultError.locked }
                let value = requestMasterPassword.map { $0(false) } ?? askPassword(create: false)
                guard let password = value else { throw CancellationError() }
                do { try await vault.unlock(password: password); break }
                catch LocalVaultError.wrongPassword { message(toolText("无法解锁", "Unable to unlock"), LocalVaultError.wrongPassword.localizedDescription) }
            }
        }
        guard epoch == lockEpoch, !Task.isCancelled else { vault.lock(); throw LocalVaultError.locked }
        let snapshot = try await vault.snapshot(requireComplete: false)
        if !snapshot.migrationComplete {
            if forRestore {
                try await vault.update(requireComplete: false) { $0.sshCopied = true; $0.aiCopied = true; $0.migrationComplete = true }
                try await recoverImport(store: store); return
            }
            guard permitsMigration else { throw LocalVaultError.notMigrated }
            let aiHistory = store.file.url.deletingLastPathComponent().appendingPathComponent("AI/History")
            let historyExists = try FileManager.default.fileExists(atPath: aiHistory.path) && FileManager.default.contentsOfDirectory(at: aiHistory, includingPropertiesForKeys: nil).contains { $0.pathExtension == "chat" }
            try await LocalVaultMigration.copySecrets(vault: vault, source: source, historyExists: historyExists)
            let paths = Set(store.value.connections.filter { $0.authenticationMethod == .privateKey }.map(\.identityFile).filter { !$0.isEmpty })
            let library = SSHKeyLibrary(directory: keyRoot)
            for record in try library.records() where record.hasPrivateKey {
                try await copyKey(path: library.privateKeyURL(record).path, id: record.id, name: record.name, epoch: epoch)
            }
            for path in paths { try await copyKey(path: path, name: URL(fileURLWithPath: path).lastPathComponent, epoch: epoch) }
            guard epoch == lockEpoch, !Task.isCancelled else { throw LocalVaultError.locked }
        }
        if snapshot.migrationComplete { try await recoverImport(store: store) }
        let keys = try await vault.snapshot(requireComplete: false).keys
        for key in keys.values { try VaultPublicKeyFiles.install(key, root: keyRoot) }
        var mapped = store.value
        for index in mapped.connections.indices where mapped.connections[index].authenticationMethod == .privateKey {
            if let key = mapped.connections[index].managedKeyID.flatMap({ keys[$0.uuidString] }) ?? keys.values.first(where: { $0.sourcePaths.contains(mapped.connections[index].identityFile) }) {
                mapped.connections[index].managedKeyID = key.id
                mapped.connections[index].identityFile = VaultPublicKeyFiles.identityPath(key.id, root: keyRoot)
            }
        }
        if mapped != store.value, !store.modify({ $0 = mapped }) { throw LocalVaultError.verification }
        if !snapshot.migrationComplete { try await vault.update(requireComplete: false) { $0.migrationComplete = true } }
        guard epoch == lockEpoch, !Task.isCancelled else { vault.lock(); throw LocalVaultError.locked }
    }
    private func copyKey(path: String, id: UUID? = nil, name: String, epoch: UUID) async throws {
        let snapshot = try await vault.snapshot(requireComplete: false)
        let keyRoot = store?.file.url.deletingLastPathComponent().appendingPathComponent("Keys") ?? DocklarkDataPaths.standard.keys
        if snapshot.keys.values.contains(where: { $0.sourcePaths.contains(path) || $0.id == id || VaultPublicKeyFiles.identityPath($0.id, root: keyRoot) == path }) { return }
        let keyID = id ?? UUID()
        var passphrase = ""
        while true {
            guard epoch == lockEpoch, !Task.isCancelled else { throw LocalVaultError.locked }
            do {
                let pass = passphrase
                var loaded = try await Task.detached { try LocalSSHKeyStorage.readSource(path: path, id: keyID, name: name, passphrase: pass) }.value
                guard epoch == lockEpoch, !Task.isCancelled else { throw CancellationError() }
                loaded.sourcePaths.insert(VaultPublicKeyFiles.identityPath(keyID, root: keyRoot))
                let material = loaded
                try await vault.update(requireComplete: false) { $0.keys[keyID.uuidString] = material }
                return
            } catch {
                guard epoch == lockEpoch, !Task.isCancelled else { throw CancellationError() }
                guard FileManager.default.fileExists(atPath: path) else { throw error }
                let value = requestPrivateKeyPassword.map { $0(path) } ?? askKeyPassword(path: path)
                guard let value else { throw CancellationError() }
                passphrase = value
            }
        }
    }
    func importExternalKey(path: String) async throws -> VaultPrivateKey {
        try await ensureUnlocked()
        if let found = try await vault.snapshot().keys.values.first(where: { $0.sourcePaths.contains(path) || VaultPublicKeyFiles.identityPath($0.id) == path }) { return found }
        try await copyKey(path: path, name: URL(fileURLWithPath: path).lastPathComponent, epoch: lockEpoch)
        guard let key = try await vault.snapshot().keys.values.first(where: { $0.sourcePaths.contains(path) }) else { throw LocalVaultError.missingKey }
        return key
    }
    func lock() {
        guard !locking else { return }
        locking = true; lockEpoch = UUID(); operation?.cancel()
        AIStore.cancelBackgroundCredentialWork()
        if let activePrompt {
            if NSApp.modalWindow === activePrompt.window { NSApp.abortModal() }
            activePrompt.window.orderOut(nil)
        }
        NotificationCenter.default.post(name: Self.willLock, object: nil)
        // Snapshot encryption is completed by the AI stop handlers before the key is discarded.
        Task { @MainActor in
            await AIPersistenceTasks.flush()
            LocalSSHAgent.shared.close(); vault.lock(); locking = false
            NotificationCenter.default.post(name: Self.didLock, object: nil)
        }
    }
    func shutdown() { lockEpoch = UUID(); operation?.cancel(); LocalSSHAgent.shared.close(); vault.lock() }
    func showManagement() {
        Task { @MainActor in
            do {
                try await ensureUnlocked()
                let alert = NSAlert(); alert.messageText = toolText("Docklark 凭据库", "Docklark credential vault")
                alert.informativeText = toolText("密码、私钥和 AI 密钥已保存在本地加密库。旧钥匙串及私钥原文件暂时保留。忘记主密码无法找回，请保存完整加密备份。", "Passwords, private keys and AI secrets are stored in the local encrypted vault. Legacy sources are preserved. Keep a full encrypted backup: a forgotten master password cannot be recovered.")
                alert.addButton(withTitle: toolText("立即锁定", "Lock now")); alert.addButton(withTitle: L10n.text("common.close"))
                alert.addButton(withTitle: toolText("修改主密码…", "Change master password…"))
                if permitsMigration {
                    alert.addButton(withTitle: toolText("清理旧钥匙串…", "Clean up legacy Keychain…"))
                    alert.addButton(withTitle: toolText("清理旧私钥副本…", "Clean up legacy private key copies…"))
                }
                switch alert.runModal() {
                case .alertFirstButtonReturn: lock()
                case .alertThirdButtonReturn:
                    if let password = askPassword(create: true) { try await vault.changePassword(password) }
                case NSApplication.ModalResponse(rawValue: 1003):
                    guard confirm(toolText("清理旧钥匙串？", "Remove legacy Keychain credentials?"), toolText("请先导出并核验完整加密备份。旧版 Docklark 将无法继续读取已清理的凭据。私钥原文件不会删除。", "Export and verify a full encrypted backup first. Older Docklark versions will lose access to removed credentials. Original private key files are preserved."), accept: L10n.text("common.delete")) else { return }
                    let source = self.source
                    try await vault.verify()
                    let data = try await vault.snapshot()
                    let oldPasswords = try await Task.detached { try source.passwords() }.value
                    let oldAI = try await Task.detached { try source.aiSecrets() }.value
                    guard oldPasswords.allSatisfy({ data.passwords[$0.key] == $0.value }), oldAI.allSatisfy({ data.ai[$0.key] == $0.value }) else { throw LocalVaultError.conflict }
                    try await Task.detached { try source.cleanup() }.value
                case NSApplication.ModalResponse(rawValue: 1004):
                    guard confirm(toolText("清理旧私钥副本？", "Remove legacy private key copies?"), toolText("请先导出并核验完整备份。只删除 Docklark 密钥目录中与加密库内容完全一致的旧私钥文件；外部原文件保留。", "Export and verify a full backup first. Only matching legacy private files inside Docklark's key library are removed. External source files are preserved."), accept: L10n.text("common.delete")) else { return }
                    try await vault.verify()
                    let payload = try await vault.snapshot()
                    for key in payload.keys.values {
                        let path = DocklarkDataPaths.standard.keys.appendingPathComponent(key.id.uuidString).appendingPathComponent("key")
                        guard FileManager.default.fileExists(atPath: path.path) else { continue }
                        guard try SSHKeyLibrary.readRegularFile(path, maximumBytes: 1024 * 1024) == key.data else { throw LocalVaultError.conflict }
                        let parent = xs_open_directory(path.deletingLastPathComponent().path)
                        guard parent >= 0 else { throw LocalVaultError.verification }
                        defer { Darwin.close(parent) }
                        guard xs_unlink_at(parent, "key") == 0 else { throw LocalVaultError.verification }
                    }
                default: break
                }
            } catch is CancellationError {} catch { message(toolText("凭据库操作未完成", "Vault operation incomplete"), error.localizedDescription) }
        }
    }
    static func makePasswordPrompt(create: Bool) -> (NSAlert, NSSecureTextField, NSSecureTextField) {
        let field = NSSecureTextField(), again = NSSecureTextField()
        field.setAccessibilityLabel(toolText("主密码", "Master password")); again.setAccessibilityLabel(toolText("确认主密码", "Confirm master password"))
        let rows = create ? [[label(toolText("主密码", "Master password")), field], [label(toolText("确认主密码", "Confirm master password")), again]] : [[label(toolText("主密码", "Master password")), field]]
        let grid = NSGridView(views: rows); grid.rowSpacing = 10; grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing; grid.column(at: 1).xPlacement = .fill
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
        if create { again.widthAnchor.constraint(equalTo: field.widthAnchor).isActive = true }
        grid.frame.size = NSSize(width: max(460, grid.fittingSize.width), height: create ? 72 : 32)
        let alert = NSAlert(); alert.messageText = create ? toolText("设置 Docklark 主密码", "Set a Docklark master password") : toolText("解锁 Docklark 凭据库", "Unlock the Docklark credential vault")
        alert.informativeText = create ? toolText("请选择足够长且独立的主密码，忘记后无法找回。首次迁移可能需要授权读取旧钥匙串；迁移成功后不再访问。", "Choose a long, unique password; it cannot be recovered. Initial migration may request legacy Keychain access. Successful migration ends that dependency.") : toolText("此密码用于 Docklark 本地加密库，不是 macOS 登录密码。", "Use your Docklark master password, which is separate from your macOS login password.")
        alert.accessoryView = grid; alert.addButton(withTitle: create ? L10n.text("common.save") : toolText("解锁", "Unlock")); alert.addButton(withTitle: L10n.text("common.cancel"))
        return (alert, field, again)
    }
    private func askPassword(create: Bool) -> String? {
        let (alert, field, again) = Self.makePasswordPrompt(create: create)
        activePrompt = alert
        defer { field.stringValue = ""; again.stringValue = ""; activePrompt = nil }
        while alert.runModal() == .alertFirstButtonReturn {
            guard !field.stringValue.isEmpty, !create || field.stringValue.utf8.elementsEqual(again.stringValue.utf8) else {
                alert.informativeText = toolText("主密码不能为空，两次输入必须一致。", "Enter a nonempty password and matching confirmation."); continue
            }
            return field.stringValue
        }
        return nil
    }
    private func askKeyPassword(path: String) -> String? {
        let alert = NSAlert(), field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 400, height: 26))
        alert.messageText = toolText("导入私钥需要原口令", "Enter the private key passphrase")
        alert.informativeText = path + "\n" + toolText("口令将一并保存在本地加密库。取消后保留迁移进度。", "The passphrase is saved inside the encrypted vault. Cancel to preserve progress and retry later.")
        alert.accessoryView = field; alert.addButton(withTitle: L10n.text("common.continue")); alert.addButton(withTitle: L10n.text("common.cancel"))
        activePrompt = alert
        defer { field.stringValue = ""; activePrompt = nil }
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
    private func recoverImport(store: CatalogStore) async throws {
        try await VaultBackupTransaction.recover(store: store, vault: vault)
    }
}
