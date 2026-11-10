import AppKit
import SessionCore

@MainActor
enum SensitiveSnippet {
    static func account(_ id: UUID) -> String { "snippet:" + id.uuidString }
    static func edit(store: CatalogStore, command: QuickCommand? = nil) {
        let form = WorkbenchForm(title: toolText("敏感片段 · 加密库", "Sensitive snippet · Encrypted vault"))
        let name = NSTextField(string: command?.name ?? ""), group = NSPopUpButton(), secret = NSSecureTextField()
        CommandGroupDialogs.populate(group, groups: store.value.allCommandGroups, selected: command?.group ?? CommandGroup.defaultName)
        form.addRow(toolText("名称", "Name"), name); form.addRow(toolText("分组", "Group"), group)
        form.addRow(toolText("敏感内容", "Sensitive value"), secret)
        form.body.addArrangedSubview(NSTextField(wrappingLabelWithString: toolText("值只保存在 Docklark 本地加密库；仅向当前单一终端发送，不加回车，不进入历史和广播。发送时会暂停会话记录。", "The value stays in the Docklark encrypted vault. Send only to the current terminal, without Return, history or broadcast. Sending pauses transcript recording.")))
        form.validate = { try SSHPasswordPolicy.validate(secret.stringValue); guard !name.stringValue.isEmpty else { throw ConfigurationError("请输入名称 / Enter a name") } }
        guard form.run() else { secret.stringValue = ""; return }
        var next = command ?? QuickCommand(); next.name = name.stringValue; next.group = group.selectedItem?.representedObject as? String ?? CommandGroup.defaultName
        let value = secret.stringValue; secret.stringValue = ""
        Task { await store.saveSensitiveSnippet(next, value: value, expected: command) }
    }
    static func migrate(_ command: QuickCommand, store: CatalogStore) {
        guard command.secretReference == nil, !command.text.contains("\n"),
              confirm(toolText("转换为敏感片段", "Convert to sensitive snippet"), command.name + "\n\n" + toolText("保存到本地加密库成功后，配置中将移除原文。发送方式改为当前单一终端、仅发送。", "After encrypted vault storage succeeds, remove the plaintext from the catalog. Sending becomes current-terminal, send-only."), accept: toolText("转换", "Convert")) else { return }
        Task { await store.saveSensitiveSnippet(command, value: command.text, expected: command) }
    }
    static func send(_ command: QuickCommand, to session: SSHSession, store: CatalogStore) {
        guard let id = command.secretReference, session.canAcceptInput else { return }
        let ticket = session.inputGeneration
        Task { [weak session] in
            do {
                guard let value = try await store.passwords.password(account: account(id)), let session,
                      session.inputGeneration == ticket, session.canAcceptInput,
                      (session.ownerWindow?.windowController as? SessionWindowController)?.selected === session,
                      session.ownerWindow?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
                session.workbench?.pauseLogging()
                _ = try session.sendInteractiveInput(value, execute: false, expectedGeneration: ticket)
            } catch { message(toolText("敏感片段未发送", "Sensitive snippet was not sent"), error.localizedDescription) }
        }
    }
}

extension CatalogStore {
    func saveSensitiveSnippet(_ command: QuickCommand, value: String, expected: QuickCommand? = nil) async {
        do {
            try SSHPasswordPolicy.validate(value)
            try await performPasswordMaintenance {
                if let expected, self.value.commands.first(where: { $0.id == expected.id }) != expected { throw ConfigurationError("命令已变化，请重新打开 / Command changed; reopen it") }
                let id = UUID(), account = SensitiveSnippet.account(id)
                var next = command; next.secretReference = id; next.text = ""; next.mode = .send; next.templateEnabled = nil; next.parameters = nil
                try next.validate()
                try await passwords.save(value, account: account)
                var updated = self.value
                if let index = updated.commands.firstIndex(where: { $0.id == next.id }) { updated.commands[index] = next } else { updated.commands.append(next) }
                do { try file.save(updated); publishSensitiveSnippet(updated) }
                catch { try? await passwords.remove(account: account); throw error }
            }
        } catch { reportError(toolText("敏感片段未保存", "Sensitive snippet was not saved"), error.localizedDescription) }
    }
}
