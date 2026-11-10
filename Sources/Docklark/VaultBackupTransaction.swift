import Foundation
import SessionCore

enum VaultPublicKeyFiles {
    static func identityPath(_ id: UUID, root: URL = DocklarkDataPaths.standard.keys) -> String {
        root.appendingPathComponent(id.uuidString).appendingPathComponent("key.pub").path
    }
    static func install(_ key: VaultPrivateKey, root: URL = DocklarkDataPaths.standard.keys) throws {
        let directory = root.appendingPathComponent(key.id.uuidString), publicURL = directory.appendingPathComponent("key.pub")
        try AIFileIO.directory(root); try AIFileIO.directory(directory)
        if FileManager.default.fileExists(atPath: publicURL.path) {
            let existing = try SSHKeyLibrary.readRegularFile(publicURL, maximumBytes: 65536)
            // ssh-keygen comments are not part of identity; verify the algorithm and public blob.
            guard String(decoding: existing, as: UTF8.self).split(whereSeparator: \.isWhitespace).prefix(2).map(String.init) == key.publicKey.split(whereSeparator: \.isWhitespace).prefix(2).map(String.init) else { throw LocalVaultError.conflict }
        } else { try SSHKeyLibrary.exportData(Data(key.publicKey.utf8), to: publicURL) }
        let metadata = directory.appendingPathComponent("metadata.json")
        if !FileManager.default.fileExists(atPath: metadata.path) {
            let fingerprint = String(decoding: try SSHKeyLibrary.runKeygen(["-l", "-E", "sha256", "-f", publicURL.path]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let record = SSHKeyRecord(id: key.id, name: key.name, fingerprint: fingerprint, hasPrivateKey: true, createdAt: Date())
            try SSHKeyLibrary.exportData(JSONEncoder().encode(record), to: metadata)
        }
    }
    static func removeImported(_ key: VaultPrivateKey, root: URL) throws {
        let directory = root.appendingPathComponent(key.id.uuidString)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        guard try FileManager.default.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else { throw LocalVaultError.conflict }
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        guard names.isSubset(of: ["key.pub", "metadata.json"]) else { throw LocalVaultError.conflict }
        if names.contains("key.pub") {
            let data = try SSHKeyLibrary.readRegularFile(directory.appendingPathComponent("key.pub"), maximumBytes: 65536)
            guard String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).prefix(2).map(String.init) == key.publicKey.split(whereSeparator: \.isWhitespace).prefix(2).map(String.init) else { throw LocalVaultError.conflict }
        }
        if names.contains("metadata.json") {
            let data = try SSHKeyLibrary.readRegularFile(directory.appendingPathComponent("metadata.json"), maximumBytes: 16384)
            guard try JSONDecoder().decode(SSHKeyRecord.self, from: data).id == key.id else { throw LocalVaultError.conflict }
        }
        try FileManager.default.removeItem(at: directory)
    }
}

@MainActor
enum VaultBackupTransaction {
    static func snapshot(store: CatalogStore, ids: Set<UUID>?, vault: LocalCredentialVault) async throws -> ConnectionExportSnapshot {
        let aiDirectory = store.file.url.deletingLastPathComponent().appendingPathComponent("AI")
        try AIStore.beginCredentialSnapshot(directory: aiDirectory)
        defer { AIStore.endCredentialSnapshot(directory: aiDirectory) }
        let payload = try await vault.snapshot()
        var contents = ConnectionBackupContents(archive: ConnectionArchive(catalog: store.value, ids: ids))
        var keys: [UUID: VaultPrivateKey] = [:], bindings: [String: UUID] = [:], missing = 0
        for profile in store.value.connections where ids == nil || ids!.contains(profile.id) {
            if profile.authenticationMethod == .password {
                if let password = payload.passwords[profile.credentialAccount] { contents.passwords.append(.init(connectionID: profile.id, value: password)) }
                else { missing += 1 }
            }
            if profile.authenticationMethod == .privateKey {
                guard var key = profile.managedKeyID.flatMap({ payload.keys[$0.uuidString] }) ?? payload.keys.values.first(where: { $0.sourcePaths.contains(profile.identityFile) }) else { throw LocalVaultError.missingKey }
                key.sourcePaths = []; keys[key.id] = key; bindings[profile.id.uuidString] = key.id
            }
        }
        let aiURL = store.file.url.deletingLastPathComponent().appendingPathComponent("AI/providers.json")
        var configuration = AIConfigurationFile()
        if FileManager.default.fileExists(atPath: aiURL.path) { configuration = try JSONDecoder().decode(AIConfigurationFile.self, from: AIFileIO.read(aiURL, limit: 1024 * 1024)); try configuration.validate() }
        let accounts = Set(configuration.providers.flatMap { [$0.secretReference.uuidString, "google-oauth-client-" + $0.id.uuidString, "google-oauth-session-" + $0.id.uuidString] })
        contents.privateKeys = keys.values.sorted { $0.id.uuidString < $1.id.uuidString }; contents.keyBindings = bindings
        contents.aiProviders = configuration.providers; contents.aiDefaultProviderID = configuration.defaultProviderID
        contents.aiSecrets = payload.ai.filter { accounts.contains($0.key) }
        try contents.validate()
        return ConnectionExportSnapshot(contents: contents, missingPasswordCount: missing)
    }

    static func restore(_ contents: ConnectionBackupContents, store: CatalogStore, vault: LocalCredentialVault, ifCurrent: () -> Bool) async throws {
        try contents.validate()
        let aiDirectory = store.file.url.deletingLastPathComponent().appendingPathComponent("AI")
        try AIStore.beginCredentialSnapshot(directory: aiDirectory)
        defer { AIStore.endCredentialSnapshot(directory: aiDirectory) }
        try await recover(store: store, vault: vault)
        let imported = try contents.archive.appendingWithIDMapping(to: store.value)
        var next = imported.catalog, passwords: [String: String] = [:], keys: [String: VaultPrivateKey] = [:]
        let keyRoot = store.file.url.deletingLastPathComponent().appendingPathComponent("Keys")
        var keyIDs: [UUID: UUID] = [:]
        for original in contents.privateKeys ?? [] {
            var copy = original; copy.id = UUID(); copy.sourcePaths = [VaultPublicKeyFiles.identityPath(copy.id, root: keyRoot)]
            keyIDs[original.id] = copy.id; keys[copy.id.uuidString] = copy
        }
        let restoredPasswords = Dictionary(uniqueKeysWithValues: contents.passwords.map { (imported.connectionIDs[$0.connectionID]!, $0.value) })
        let restoredKeys = Dictionary(uniqueKeysWithValues: (contents.keyBindings ?? [:]).map { (imported.connectionIDs[UUID(uuidString: $0.key)!]!, keyIDs[$0.value]!) })
        for index in next.connections.indices {
            if let password = restoredPasswords[next.connections[index].id] {
                next.connections[index].authentication = .password; passwords[next.connections[index].credentialAccount] = password
            }
            if let id = restoredKeys[next.connections[index].id] {
                next.connections[index].authentication = .privateKey; next.connections[index].managedKeyID = id
                next.connections[index].identityFile = VaultPublicKeyFiles.identityPath(id, root: keyRoot)
            }
        }
        let aiURL = store.file.url.deletingLastPathComponent().appendingPathComponent("AI/providers.json")
        let aiBefore = try FileManager.default.fileExists(atPath: aiURL.path) ? AIFileIO.read(aiURL, limit: 1024 * 1024) : nil
        var ai = try aiBefore.map { try JSONDecoder().decode(AIConfigurationFile.self, from: $0) } ?? AIConfigurationFile()
        var secrets: [String: Data] = [:]
        for provider in contents.aiProviders ?? [] {
            var copy = provider; copy.id = UUID(); copy.secretReference = UUID()
            for (old, new) in [(provider.secretReference.uuidString, copy.secretReference.uuidString), ("google-oauth-client-" + provider.id.uuidString, "google-oauth-client-" + copy.id.uuidString), ("google-oauth-session-" + provider.id.uuidString, "google-oauth-session-" + copy.id.uuidString)] {
                if let value = contents.aiSecrets?[old] { secrets[new] = value }
            }
            ai.providers.append(copy)
            if ai.defaultProviderID == nil && provider.id == contents.aiDefaultProviderID { ai.defaultProviderID = copy.id }
        }
        try ai.validate()
        let aiAfter = (contents.aiProviders?.isEmpty == false) ? try JSONEncoder().encode(ai) : aiBefore
        let catalogBefore = try store.file.encoded(store.value), catalogAfter = try store.file.encoded(next)
        guard ifCurrent(), !Task.isCancelled else { throw CancellationError() }
        let journal = VaultImportJournal(catalogBefore: catalogBefore, catalogAfter: catalogAfter, aiBefore: aiBefore, aiAfter: aiAfter, insertedPasswordAccounts: Set(passwords.keys), insertedAIAccounts: Set(secrets.keys), insertedKeyIDs: Set(keys.keys))
        let newPasswords = passwords, newSecrets = secrets, newKeys = keys
        try await vault.update { payload in
            guard payload.pendingImport == nil, newPasswords.keys.allSatisfy({ payload.passwords[$0] == nil }), newSecrets.keys.allSatisfy({ payload.ai[$0] == nil }), newKeys.keys.allSatisfy({ payload.keys[$0] == nil }) else { throw LocalVaultError.conflict }
            payload.passwords.merge(newPasswords) { _, new in new }; payload.ai.merge(newSecrets) { _, new in new }; payload.keys.merge(newKeys) { _, new in new }
            payload.pendingImport = journal
        }
        do {
            guard ifCurrent(), !Task.isCancelled else { throw CancellationError() }
            for key in keys.values { try VaultPublicKeyFiles.install(key, root: keyRoot) }
            if let aiAfter, aiAfter != aiBefore { try VaultFileIO.write(aiAfter, to: aiURL) }
            try store.file.save(next)
            // Keep the journal if finalization fails; startup recovery rolls this committed import forward.
            try await vault.update(allowPendingImport: true) { $0.pendingImport = nil }
            store.publishImportedCatalog(next); AIStore.reloadAfterVaultRestore(directory: aiURL.deletingLastPathComponent())
        } catch {
            try await recover(store: store, vault: vault)
            throw error
        }
    }

    static func recover(store: CatalogStore, vault: LocalCredentialVault) async throws {
        guard let journal = try await vault.snapshot().pendingImport else { return }
        let actual = try store.file.encoded(store.file.load())
        let aiURL = store.file.url.deletingLastPathComponent().appendingPathComponent("AI/providers.json")
        let currentAI = try FileManager.default.fileExists(atPath: aiURL.path) ? AIFileIO.read(aiURL, limit: 1024 * 1024) : nil
        guard actual == journal.catalogAfter || actual == journal.catalogBefore,
              currentAI == journal.aiAfter || currentAI == journal.aiBefore else { throw LocalVaultError.conflict }
        if actual == journal.catalogAfter {
            if let data = journal.aiAfter, currentAI != data { try VaultFileIO.write(data, to: aiURL) }
            try await vault.update(allowPendingImport: true) { $0.pendingImport = nil }
        } else {
            if let data = journal.aiBefore { try VaultFileIO.write(data, to: aiURL) }
            else if currentAI != nil { try FileManager.default.removeItem(at: aiURL) }
            let keys = try await vault.snapshot().keys
            let keyRoot = store.file.url.deletingLastPathComponent().appendingPathComponent("Keys")
            for id in journal.insertedKeyIDs {
                if let key = keys[id] { try VaultPublicKeyFiles.removeImported(key, root: keyRoot) }
            }
            try await vault.update(allowPendingImport: true) { payload in
                journal.insertedPasswordAccounts.forEach { payload.passwords.removeValue(forKey: $0) }
                journal.insertedAIAccounts.forEach { payload.ai.removeValue(forKey: $0) }
                journal.insertedKeyIDs.forEach { payload.keys.removeValue(forKey: $0) }
                payload.pendingImport = nil
            }
        }
        store.publishImportedCatalog(try store.file.load()); AIStore.reloadAfterVaultRestore(directory: aiURL.deletingLastPathComponent())
    }
}
