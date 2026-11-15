import AppKit
import CryptoKit
import SessionCore

/// Retain writes after a workspace closes, and let application termination drain them.
@MainActor
enum AIPersistenceTasks {
    private static var pending: [UUID: Task<Void, Never>] = [:]
    static var hasPending: Bool { !pending.isEmpty }
    static func track(_ id: UUID, task: Task<Void, Never>) { pending[id] = task }
    static func finished(_ id: UUID) { pending.removeValue(forKey: id) }
    static func flush() async {
        while !pending.isEmpty { for task in Array(pending.values) { await task.value } }
    }
}

enum AISecretPolicy {
    static let historyAccount = "history-key-v1"
    static func validAccount(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 512 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

protocol AISecretVault: Sendable {
    func read(_ account: String) async throws -> Data?
    func write(_ data: Data, account: String) async throws
    func remove(_ account: String) async throws
    func historyKey() async throws -> Data
    func historyKeyForPersistence() async throws -> Data
}


extension AISecretVault {
    func historyKeyForPersistence() async throws -> Data { try await historyKey() }
}

enum AIFileIO {
    static func directory(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else { throw AIError.storageUnavailable }
        } else { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    }
    static func read(_ url: URL, limit: Int) throws -> Data {
        guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else { throw AIError.storageUnavailable }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw AIError.storageUnavailable }; return data
    }
    static func write(_ data: Data, to url: URL) throws {
        try directory(url.deletingLastPathComponent())
        if FileManager.default.fileExists(atPath: url.path) {
            guard try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else { throw AIError.storageUnavailable }
        }
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

actor AIHistoryStore {
    let directory: URL
    private let vault: any AISecretVault
    private var revisions: [UUID: Int] = [:]
    private var unreadable = Set<UUID>()
    private var deleted = Set<UUID>()
    init(directory: URL, vault: any AISecretVault) { self.directory = directory; self.vault = vault }
    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".chat") }
    func save(_ conversation: AIConversation) async throws {
        guard !unreadable.contains(conversation.id), !deleted.contains(conversation.id) else { throw AIError.invalidHistory }
        try conversation.validate()
        let revision = (revisions[conversation.id] ?? 0) + 1; revisions[conversation.id] = revision
        let plain = try JSONEncoder().encode(conversation)
        guard plain.count <= 32 * 1024 * 1024 else { throw AIError.responseTooLarge }
        let key = SymmetricKey(data: try await vault.historyKeyForPersistence())
        // Awaiting the vault may allow a later save/delete. Never resurrect or overwrite it.
        guard revisions[conversation.id] == revision, !deleted.contains(conversation.id) else { return }
        if FileManager.default.fileExists(atPath: file(conversation.id).path) {
            do {
                let existing = try AIFileIO.read(file(conversation.id), limit: 32 * 1024 * 1024 + 64)
                _ = try AES.GCM.open(AES.GCM.SealedBox(combined: existing), using: key, authenticating: Data(conversation.id.uuidString.utf8))
            } catch { unreadable.insert(conversation.id); throw AIError.invalidHistory }
        }
        guard let sealed = try AES.GCM.seal(plain, using: key, authenticating: Data(conversation.id.uuidString.utf8)).combined else { throw AIError.storageUnavailable }
        try AIFileIO.write(sealed, to: file(conversation.id))
    }
    func load(_ id: UUID) async throws -> AIConversation {
        do {
            guard !deleted.contains(id) else { throw AIError.invalidHistory }
            let data = try AIFileIO.read(file(id), limit: 32 * 1024 * 1024 + 64)
            let key = SymmetricKey(data: try await vault.historyKey())
            guard !deleted.contains(id) else { throw AIError.invalidHistory }
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data(id.uuidString.utf8))
            var conversation = try JSONDecoder().decode(AIConversation.self, from: plain)
            guard conversation.id == id else { throw AIError.invalidHistory }; try conversation.validate()
            for index in conversation.messages.indices where conversation.messages[index].delivery == .queued || conversation.messages[index].delivery == .sending {
                conversation.messages[index].delivery = .failed
            }
            for index in conversation.messages.indices where conversation.messages[index].status == .streaming {
                conversation.messages[index].status = .interrupted
                // A saved queue may predate a command starting. After a crash,
                // neither "still waiting" nor "not executed" is established.
                if conversation.messages[index].toolRecord != nil {
                    conversation.messages[index].toolRecord?.state = "任务中断 · 结果需核验"
                    if conversation.messages[index].toolRecord?.output.isEmpty == true {
                        conversation.messages[index].toolRecord?.output = "历史记录可能早于最后一次执行，请核对终端；不会自动继续执行。"
                    }
                }
            }
            unreadable.remove(id)
            return conversation
        } catch is CancellationError { throw CancellationError() }
        catch let error as LocalVaultError { throw error }
        catch { unreadable.insert(id); throw AIError.invalidHistory }
    }
    struct Listing: Sendable { let conversations: [AIConversation]; let failed: Int; let hasMore: Bool }
    struct BrowsePage: Sendable { let entries: [AIHistorySummary]; let failed: Int; let nextOffset: Int; let hasMore: Bool }
    func browse(offset: Int = 0, limit: Int = 80) async throws -> BrowsePage {
        guard offset >= 0, limit > 0 else { throw AIError.invalidHistory }
        guard FileManager.default.fileExists(atPath: directory.path) else { return .init(entries: [], failed: 0, nextOffset: 0, hasMore: false) }
        try AIFileIO.directory(directory)
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "chat" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a == b ? $0.lastPathComponent < $1.lastPathComponent : a > b
            }
        let page = Array(urls.dropFirst(offset).prefix(min(100, limit)))
        // A denied unlock is a retryable vault error, not dozens of corrupt files.
        if !page.isEmpty { _ = try await vault.historyKey() }
        var entries: [AIHistorySummary] = [], failed = 0
        for url in page {
            try Task.checkCancellation()
            do { entries.append(AIHistorySummary(try await load(UUID(uuidString: url.deletingPathExtension().lastPathComponent)!))) }
            catch is CancellationError { throw CancellationError() }
            catch let error as LocalVaultError { throw error }
            catch { failed += 1 }
        }
        let next = offset + page.count
        return .init(entries: entries.sorted { $0.conversation.updatedAt > $1.conversation.updatedAt }, failed: failed, nextOffset: next, hasMore: next < urls.count)
    }
    func rename(_ id: UUID, title: String) async throws {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw AIError.invalidHistory }
        let revision = revisions[id, default: 0]
        var conversation = try await load(id)
        guard revisions[id, default: 0] == revision else { throw AIError.invalidHistory }
        conversation.title = String(value.prefix(100)); try await save(conversation)
    }
    func list(limit: Int = 100) async throws -> Listing {
        guard FileManager.default.fileExists(atPath: directory.path) else { return Listing(conversations: [], failed: 0, hasMore: false) }
        try AIFileIO.directory(directory)
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "chat" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >
                ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        var result: [AIConversation] = [], failed = 0
        for url in urls.prefix(limit) {
            try Task.checkCancellation()
            do {
                var metadata = try await load(UUID(uuidString: url.deletingPathExtension().lastPathComponent)!)
                metadata.messages = []; result.append(metadata)
            } catch is CancellationError { throw CancellationError() }
            catch let error as LocalVaultError { throw error }
            catch { failed += 1 }
        }
        return Listing(conversations: result.sorted { $0.updatedAt > $1.updatedAt }, failed: failed, hasMore: urls.count > limit)
    }
    func remove(_ id: UUID) throws {
        revisions[id, default: 0] += 1
        if FileManager.default.fileExists(atPath: file(id).path) { try FileManager.default.removeItem(at: file(id)) }
        deleted.insert(id)
        unreadable.remove(id)
    }
}

@MainActor
final class AIStore {
    static let changed = Notification.Name("Docklark.AIConfigurationChanged")
    private static var stores: [URL: AIStore] = [:]
    private static var externalTransactions: Set<String> = []
    static func beginCredentialSnapshot(directory: URL) throws {
        let path = directory.standardizedFileURL.path
        guard !externalTransactions.contains(path), !stores.values.contains(where: { $0.directory.standardizedFileURL.path == path && $0.busy }) else { throw LocalVaultError.conflict }
        externalTransactions.insert(path)
    }
    static func endCredentialSnapshot(directory: URL) { externalTransactions.remove(directory.standardizedFileURL.path) }
    static var isSavingAnyConfiguration: Bool { stores.values.contains { $0.busy } }
    static func cancelBackgroundCredentialWork() { stores.values.forEach { $0.cancelCredentialWork() } }
    func cancelCredentialWork() {
        for task in oauthRefreshTasks.values { task.cancel() }
        oauthRefreshTasks.removeAll()
        for id in Set(oauthEpochs.keys).union(configuration.providers.map(\.id)) { oauthEpochs[id] = UUID() }
    }
    static func forCatalog(_ catalog: CatalogStore) -> AIStore {
        let directory = catalog.file.url.deletingLastPathComponent().appendingPathComponent("AI", isDirectory: true)
        if let store = stores[directory] { return store }
        let store = AIStore(directory: directory, writable: { [weak catalog] in catalog?.loadError == nil && catalog != nil })
        stores[directory] = store; return store
    }
    static func reloadAfterVaultRestore(directory: URL) {
        guard let store = stores.values.first(where: { $0.directory.standardizedFileURL.path == directory.standardizedFileURL.path }) else { return }
        do {
            let data = try AIFileIO.read(directory.appendingPathComponent("providers.json"), limit: 1024 * 1024)
            let config = try JSONDecoder().decode(AIConfigurationFile.self, from: data)
            try config.validate(); store.configuration = config; store.error = nil
            NotificationCenter.default.post(name: Self.changed, object: store)
        } catch { store.error = error.localizedDescription }
    }
    let directory: URL
    private(set) var modelLibrary = AIModelLibrary()
    let history: AIHistoryStore
    private let vault: any AISecretVault
    var oauthEpochs: [UUID: UUID] = [:]
    var oauthRefreshTasks: [UUID: Task<GoogleOAuthToken, Error>] = [:]
    func readOAuthSecret(_ account: String) async throws -> Data? { try await vault.read(account) }
    func writeOAuthSecret(_ data: Data, account: String) async throws { guard writable(), error == nil, !Self.externalTransactions.contains(directory.standardizedFileURL.path) else { throw AIError.storageUnavailable }; try await vault.write(data, account: account) }
    func removeOAuthSecret(_ account: String) async throws { guard writable(), error == nil, !Self.externalTransactions.contains(directory.standardizedFileURL.path) else { throw AIError.storageUnavailable }; try await vault.remove(account) }
    private let writable: () -> Bool
    private(set) var configuration = AIConfigurationFile()
    private(set) var error: String?
    private(set) var busy = false
    private var url: URL { directory.appendingPathComponent("providers.json") }
    init(directory: URL, vault: any AISecretVault = LocalAISecrets.shared, writable: @escaping () -> Bool = { true }) {
        self.directory = directory; self.vault = vault; self.writable = writable
        if let data = try? AIFileIO.read(directory.appendingPathComponent("models.json"), limit: 2 * 1024 * 1024), let library = try? JSONDecoder().decode(AIModelLibrary.self, from: data) { modelLibrary = library }
        history = AIHistoryStore(directory: directory.appendingPathComponent("History", isDirectory: true), vault: vault)
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                configuration = try JSONDecoder().decode(AIConfigurationFile.self, from: AIFileIO.read(url, limit: 1024 * 1024))
                try configuration.validate()
            }
        } catch { configuration = AIConfigurationFile(); self.error = toolText("AI 配置无法读取，原文件已保留。", "AI configuration is unreadable; the original file is preserved.") }
    }
    func modelIDs(for provider: AIProviderConfiguration) -> [String] {
        if let enabled = provider.enabledModels { return AIModelDescriptor.conversations(enabled).map(\.id) }
        return cachedModelIDs(for: provider)
    }
    func cachedModelIDs(for provider: AIProviderConfiguration) -> [String] {
        let id = provider.id.uuidString
        return AIModelDescriptor.conversations((modelLibrary.models[id] ?? []) + (modelLibrary.recent[id] ?? []) + (provider.enabledModels ?? []) + [provider.model]).map(\.id).filter { !$0.isEmpty }
    }
    func cacheCatalog(_ catalog: [AIModelDescriptor], providerID: UUID) throws {
        var next = modelLibrary; let id = providerID.uuidString
        next.models[id] = catalog.filter(\.isConversation).map(\.id)
        var capacities = next.capacities ?? [:]
        capacities[id] = Dictionary(catalog.compactMap { value in value.contextWindow.map { (value.id, $0) } }, uniquingKeysWith: { a, _ in a })
        next.capacities = capacities; try saveModels(next)
    }
    private func saveModels(_ next: AIModelLibrary) throws {
        guard writable(), error == nil else { throw AIError.storageUnavailable }
        try AIFileIO.write(JSONEncoder().encode(next), to: directory.appendingPathComponent("models.json"))
        modelLibrary = next; NotificationCenter.default.post(name: Self.changed, object: self)
    }
    func cacheModels(_ models: [String], providerID: UUID) throws {
        var next = modelLibrary; next.models[providerID.uuidString] = AIModelDescriptor.conversations(Array(models.prefix(10000))).map(\.id)
        try saveModels(next)
    }
    func rememberModel(_ model: String, providerID: UUID) throws {
        var next = modelLibrary; let id = providerID.uuidString
        next.recent[id] = Array(([model] + (next.recent[id] ?? []).filter { $0 != model }).prefix(12)); try saveModels(next)
    }
    func favoriteModel(_ model: String, providerID: UUID) throws {
        guard !model.isEmpty, model.utf8.count <= 256 else { throw AIError.invalidConfiguration }
        var next = modelLibrary; let id = providerID.uuidString
        if next.favorites[id]?.contains(model) == true { next.favorites[id]?.removeAll { $0 == model } }
        else { next.favorites[id, default: []].append(model) }; try saveModels(next)
    }
    func credentials(for provider: AIProviderConfiguration) async throws -> AICredentials {
        do {
            guard let data = try await vault.read(provider.secretReference.uuidString) else { return AICredentials() }
            let credentials = try JSONDecoder().decode(AICredentials.self, from: data); try credentials.validate(); return credentials
        } catch is CancellationError { throw CancellationError() }
        catch { throw (error as? AIError) ?? AIError.storageUnavailable }
    }
    private func persist(_ next: AIConfigurationFile) throws {
        guard error == nil, writable(), !Self.externalTransactions.contains(directory.standardizedFileURL.path) else { throw AIError.storageUnavailable }
        try next.validate(); let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AIFileIO.write(encoder.encode(next), to: url); configuration = next
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    func save(_ provider: AIProviderConfiguration, credentials: AICredentials, makeDefault: Bool) async throws {
        guard !busy, error == nil, !Self.externalTransactions.contains(directory.standardizedFileURL.path), writable() else { throw AIError.storageUnavailable }
        try provider.validate(); try credentials.validate(); busy = true; defer { busy = false }
        let old = configuration.providers.first { $0.id == provider.id }
        var nextProvider = provider; nextProvider.secretReference = UUID()
        try await vault.write(JSONEncoder().encode(credentials), account: nextProvider.secretReference.uuidString)
        do {
            var next = configuration
            if let index = next.providers.firstIndex(where: { $0.id == provider.id }) { next.providers[index] = nextProvider }
            else { next.providers.append(nextProvider) }
            if makeDefault || next.defaultProviderID == nil { next.defaultProviderID = provider.id }
            try persist(next)
        } catch { try? await vault.remove(nextProvider.secretReference.uuidString); throw error }
        if let old { try await vault.remove(old.secretReference.uuidString) }
    }
    func remove(_ id: UUID) async throws {
        guard !busy, error == nil, !Self.externalTransactions.contains(directory.standardizedFileURL.path), writable(), let old = configuration.providers.first(where: { $0.id == id }) else { throw AIError.storageUnavailable }
        busy = true; defer { busy = false }
        var next = configuration; next.providers.removeAll { $0.id == id }
        if next.defaultProviderID == id { next.defaultProviderID = next.providers.first?.id }
        try persist(next); try await vault.remove(old.secretReference.uuidString); try await disconnectGoogle(id, removeClient: true)
    }
}
