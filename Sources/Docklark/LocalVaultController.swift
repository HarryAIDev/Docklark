import AppKit
import SessionCore

@MainActor
final class LocalVaultController {
    static let shared = LocalVaultController()
    static let willLock = Notification.Name("Docklark.CredentialVaultWillLock")
    static let didLock = Notification.Name("Docklark.CredentialVaultDidLock")
    private weak var store: CatalogStore?
    private var operation: Task<Void, Error>?
    private var beganStartupUnlock = false
    private var lockEpoch = UUID()
    private var locking = false
    private var activePrompt: NSAlert?
    private let vault: LocalCredentialVault
    var requestMasterPassword: ((Bool) -> String?)?
    var requestPrivateKeyPassword: ((String) -> String?)?
    init(vault: LocalCredentialVault = .shared) { self.vault = vault }
    var isRunning: Bool { operation != nil }
    var isSavingCredentials: Bool { store?.isSavingCredentials == true }
    func configure(store: CatalogStore) {
        guard vault !== LocalCredentialVault.shared || ApplicationStartup.ownsDataDirectory else { return }
        self.store = store
        guard vault === LocalCredentialVault.shared else { return }
        SSHKeySecretStorageRegistry.install(LocalSSHKeyStorage(vault: vault))
        LocalSSHAgent.shared.observeSystemTransitions()
    }
    func beginStartupUnlock() -> Task<Void, Error>? {
        guard !beganStartupUnlock, !locking, let store, store.loadError == nil else { return nil }
        beganStartupUnlock = true
        let epoch = lockEpoch
        return startOperation { try await self.unlockOnStartup(store: store, epoch: epoch) }
    }
    func ensureUnlocked(forRestore: Bool = false) async throws {
        guard !locking, let store, store.loadError == nil else { throw LocalVaultError.locked }
        let epoch = lockEpoch
        while let operation {
            do { try await operation.value }
            catch LocalVaultError.notMigrated where forRestore { }
        }
        try Task.checkCancellation()
        guard epoch == lockEpoch, !locking else { throw LocalVaultError.locked }
        let state = try vault.snapshotSync(requireComplete: false)
        if state.pendingImport != nil, store.isSavingCredentials { throw LocalVaultError.conflict }
        if state.migrationComplete, state.pendingImport == nil { return }
        guard state.migrationComplete || forRestore else { throw LocalVaultError.notMigrated }
        let task = startOperation { try await self.finishOpening(store: store, epoch: epoch, forRestore: forRestore) }
        try await task.value
    }
    private func startOperation(_ body: @escaping @MainActor () async throws -> Void) -> Task<Void, Error> {
        let task = Task {
            defer { operation = nil }
            try await body()
        }
        operation = task
        return task
    }
    private func unlockOnStartup(store: CatalogStore, epoch: UUID) async throws {
        guard epoch == lockEpoch, !Task.isCancelled else { throw LocalVaultError.locked }
        if !vault.exists {
            let dataDirectory = store.file.url.deletingLastPathComponent()
            let libraryHasKeys = !(try SSHKeyLibrary(directory: dataDirectory.appendingPathComponent("Keys")).records()).isEmpty
            let legacyExists = !store.value.connections.isEmpty || store.value.commands.contains { $0.secretReference != nil }
                || FileManager.default.fileExists(atPath: dataDirectory.appendingPathComponent("AI/providers.json").path)
                || libraryHasKeys
            let value = requestMasterPassword.map { $0(true) } ?? askPassword(create: true, forLegacyBackup: legacyExists)
            guard let password = value else { throw CancellationError() }
            try await vault.create(password: password, completed: !legacyExists)
            guard epoch == lockEpoch, !Task.isCancelled else { vault.lock(); throw LocalVaultError.locked }
            return
        }
        if !vault.isUnlocked {
            while true {
                guard epoch == lockEpoch, !Task.isCancelled else { throw LocalVaultError.locked }
                let value = requestMasterPassword.map { $0(false) } ?? askPassword(create: false)
                guard let password = value else { throw CancellationError() }
                do { try await vault.unlock(password: password); break }
                catch LocalVaultError.wrongPassword { message(toolText("无法解锁", "Unable to unlock"), LocalVaultError.wrongPassword.localizedDescription) }
            }
        }
        try await finishOpening(store: store, epoch: epoch, forRestore: false)
    }
    private func finishOpening(store: CatalogStore, epoch: UUID, forRestore: Bool) async throws {
        guard epoch == lockEpoch, !Task.isCancelled else { vault.lock(); throw LocalVaultError.locked }
        let snapshot = try await vault.snapshot(requireComplete: false)
        if !snapshot.migrationComplete {
            if forRestore {
                try await vault.update(requireComplete: false) { $0.sshCopied = true; $0.aiCopied = true; $0.migrationComplete = true }
                try await recoverImport(store: store); return
            }
            throw LocalVaultError.notMigrated
        }
        try await recoverImport(store: store)
        let keys = try await vault.snapshot(requireComplete: false).keys
        let keyRoot = store.file.url.deletingLastPathComponent().appendingPathComponent("Keys")
        for key in keys.values { try VaultPublicKeyFiles.install(key, root: keyRoot) }
        var mapped = store.value
        for index in mapped.connections.indices where mapped.connections[index].authenticationMethod == .privateKey {
            if let key = mapped.connections[index].managedKeyID.flatMap({ keys[$0.uuidString] }) ?? keys.values.first(where: { $0.sourcePaths.contains(mapped.connections[index].identityFile) }) {
                mapped.connections[index].managedKeyID = key.id
                mapped.connections[index].identityFile = VaultPublicKeyFiles.identityPath(key.id, root: keyRoot)
            }
        }
        if mapped != store.value, !store.modify({ $0 = mapped }) { throw LocalVaultError.verification }
        guard epoch == lockEpoch, !Task.isCancelled else { vault.lock(); throw LocalVaultError.locked }
    }
    private func copyKey(path: String, name: String, epoch: UUID) async throws {
        let snapshot = try await vault.snapshot(requireComplete: false)
        let keyRoot = store?.file.url.deletingLastPathComponent().appendingPathComponent("Keys") ?? DocklarkDataPaths.standard.keys
        if snapshot.keys.values.contains(where: { $0.sourcePaths.contains(path) || VaultPublicKeyFiles.identityPath($0.id, root: keyRoot) == path }) { return }
        let keyID = UUID()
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
        CodexAccountSession.shared.close()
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
    func shutdown() { lockEpoch = UUID(); operation?.cancel(); CodexAccountSession.shared.close(); LocalSSHAgent.shared.close(); vault.lock() }
    func showManagement() {
        Task { @MainActor in
            do {
                try await ensureUnlocked()
                let alert = NSAlert(); alert.messageText = toolText("Docklark 凭据库", "Docklark credential vault")
                alert.informativeText = toolText("密码、私钥和 AI 密钥保存在本地加密库。手动锁定后，请重新启动 Docklark 解锁。忘记主密码无法找回，请保存完整加密备份。", "Passwords, private keys and AI secrets are stored in the local encrypted vault. After locking it manually, restart Docklark to unlock it. Keep a full encrypted backup: a forgotten master password cannot be recovered.")
                alert.addButton(withTitle: toolText("立即锁定", "Lock now")); alert.addButton(withTitle: L10n.text("common.close"))
                alert.addButton(withTitle: toolText("修改主密码…", "Change master password…"))
                switch alert.runModal() {
                case .alertFirstButtonReturn: lock()
                case .alertThirdButtonReturn:
                    if let password = askPassword(create: true) { try await vault.changePassword(password) }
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
        alert.informativeText = create ? toolText("请选择足够长且独立的主密码，忘记后无法找回。密码、私钥和 AI 密钥仅保存在本地加密库。", "Choose a long, unique password; it cannot be recovered. Passwords, private keys and AI secrets are stored only in the local encrypted vault.") : toolText("此密码用于 Docklark 本地加密库，不是 macOS 登录密码。", "Use your Docklark master password, which is separate from your macOS login password.")
        alert.accessoryView = grid; alert.addButton(withTitle: create ? L10n.text("common.save") : toolText("解锁", "Unlock")); alert.addButton(withTitle: L10n.text("common.cancel"))
        return (alert, field, again)
    }
    private func askPassword(create: Bool, forLegacyBackup: Bool = false) -> String? {
        let (alert, field, again) = Self.makePasswordPrompt(create: create)
        if forLegacyBackup {
            alert.informativeText = toolText("检测到旧配置。若要从完整加密备份恢复，请设置足够长且独立的主密码。若要先使用 0.2.134 迁移版，请选择取消。", "Existing configuration was found. Choose a long, unique master password to prepare for restoring a full encrypted backup. Choose Cancel to use the 0.2.134 migration release first.")
            alert.buttons[0].title = toolText("设置并准备恢复", "Set password for restore")
        }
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
        alert.informativeText = path + "\n" + toolText("口令将一并保存在本地加密库，原私钥文件保留。", "The passphrase is saved inside the encrypted vault. The source file is preserved.")
        alert.accessoryView = field; alert.addButton(withTitle: L10n.text("common.continue")); alert.addButton(withTitle: L10n.text("common.cancel"))
        activePrompt = alert
        defer { field.stringValue = ""; activePrompt = nil }
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
    private func recoverImport(store: CatalogStore) async throws {
        try await VaultBackupTransaction.recover(store: store, vault: vault)
    }
}
