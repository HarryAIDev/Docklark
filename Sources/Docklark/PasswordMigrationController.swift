import AppKit
import SessionCore

/// Owns one migration UI for the whole app. Neither SSH helpers nor individual tabs own a vault.
@MainActor
final class PasswordMigrationController: NSObject, NSWindowDelegate {
    private let store: CatalogStore
    private var operation: Task<Bool, Never>?
    private(set) var progressWindow: NSWindow?
    private var progressStack: NSStackView?
    private let status = NSTextField(wrappingLabelWithString: "")
    private let indicator = NSProgressIndicator()
    private let stop = NSButton()
    private var lastError: String?
    private(set) var progress = PasswordMigrationProgress()
    var isRunning: Bool { operation != nil }
    // UI seams keep unit tests away from modal dialogs and the real login keychain.
    var confirmMigration: (() async -> Bool)?
    var reportError: (String) -> Void = { message(L10n.text("password_vault.title"), $0) }

    init(store: CatalogStore) { self.store = store }

    func offerAtStartup() async {
        guard store.loadError == nil else { return }
        do {
            let legacy = try await store.passwords.legacyAccounts()
            if !legacy.isDisjoint(with: store.passwordAccounts) { _ = await run() }
        } catch { presentError(error) }
    }

    func prepareAccess(account: String) async -> Bool {
        let alreadyOffered = operation != nil
        if let operation { _ = await operation.value }
        guard !Task.isCancelled else { return false }
        do {
            _ = try await store.passwords.password(account: account)
            lastError = nil; return true
        } catch PasswordVaultError.migrationRequired {
            guard !alreadyOffered else { return false }
            guard await run(), !Task.isCancelled else { return false }
            do {
                _ = try await store.passwords.password(account: account)
                lastError = nil; return true
            } catch { presentError(error); return false }
        } catch {
            if !Task.isCancelled { presentError(error) }
            return false
        }
    }

    @discardableResult
    func run() async -> Bool {
        if let operation { return await operation.value }
        progressWindow?.delegate = nil; progressWindow?.close()
        progressWindow = nil; progressStack = nil
        let task = Task { await performMigration() }
        operation = task
        defer { operation = nil }
        return await task.value
    }

    private func performMigration() async -> Bool {
        let accepted: Bool
        if let confirmMigration { accepted = await confirmMigration() }
        else {
            let alert = NSAlert()
            alert.messageText = L10n.text("password_vault.migrate")
            alert.informativeText = L10n.text("password_vault.migration_explanation")
            alert.addButton(withTitle: L10n.text("password_vault.start_migration"))
            alert.addButton(withTitle: L10n.text("password_vault.later"))
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                accepted = await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
            } else { accepted = alert.runModal() == .alertFirstButtonReturn }
        }
        guard accepted, !Task.isCancelled else { return false }
        progress = PasswordMigrationProgress()
        defer { stop.isEnabled = true; resizeProgressWindow() }
        if confirmMigration == nil { showProgress() }
        do {
            try await store.performPasswordMaintenance {
                // Snapshot inside the same gate used by connection edits/deletions.
                let legacy = try await store.passwords.legacyAccounts()
                let accounts = store.passwordAccounts.filter { legacy.contains($0) }
                try await store.passwords.migrate(accounts: accounts) { [weak self] in self?.update($0) }
            }
            status.stringValue = L10n.text("password_vault.finished", "\(progress.processed)", "\(progress.missing)")
            stop.title = L10n.text("common.close")
            lastError = nil
            return true
        } catch {
            status.stringValue = (error is CancellationError ? L10n.text("password_vault.paused") : error.localizedDescription)
                + "\n" + L10n.text("password_vault.progress", "\(progress.processed)", "\(progress.total)", "\(progress.pendingCleanup)")
            stop.title = L10n.text("common.close")
            return false
        }
    }

    private func presentError(_ error: Error) {
        let detail = error.localizedDescription
        guard detail != lastError else { return }
        lastError = detail; reportError(detail)
    }
    func showProgress() {
        progressWindow?.delegate = nil
        progressWindow?.close()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L10n.text("password_vault.migrate")
        window.isReleasedWhenClosed = false; window.delegate = self
        status.stringValue = L10n.text("password_vault.preparing")
        status.lineBreakMode = .byWordWrapping
        status.preferredMaxLayoutWidth = 470
        indicator.isIndeterminate = false; indicator.minValue = 0; indicator.maxValue = 1; indicator.doubleValue = 0
        stop.title = L10n.text("password_vault.stop"); stop.target = self; stop.action = #selector(stopOrClose)
        stop.isEnabled = true
        stop.bezelStyle = .rounded
        let explanation = NSTextField(wrappingLabelWithString: L10n.text("password_vault.stop_explanation"))
        explanation.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        explanation.preferredMaxLayoutWidth = 470
        let stack = NSStackView(views: [status, indicator, explanation, stop])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        if let content = window.contentView {
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
                stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
                indicator.widthAnchor.constraint(equalTo: stack.widthAnchor),
                status.widthAnchor.constraint(equalTo: stack.widthAnchor),
                explanation.widthAnchor.constraint(equalTo: stack.widthAnchor)
            ])
        }
        progressWindow = window; progressStack = stack
        resizeProgressWindow(); window.center(); window.makeKeyAndOrderFront(nil)
    }
    private func resizeProgressWindow() {
        guard let window = progressWindow, let stack = progressStack else { return }
        stack.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: 510, height: max(210, stack.fittingSize.height + 40)))
    }
    func update(_ value: PasswordMigrationProgress) {
        progress = value
        indicator.maxValue = Double(max(value.total, 1)); indicator.doubleValue = Double(value.processed)
        status.stringValue = L10n.text("password_vault.progress", "\(value.processed)", "\(value.total)", "\(value.pendingCleanup)")
        resizeProgressWindow()
    }
    @objc private func stopOrClose() {
        if let operation {
            operation.cancel(); stop.isEnabled = false
            status.stringValue = L10n.text("password_vault.stopping")
            resizeProgressWindow()
        } else { progressWindow?.close() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard operation != nil else { return true }
        stopOrClose(); return false
    }
}
