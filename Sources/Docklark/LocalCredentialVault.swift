import Foundation
import CryptoKit
import Security
import Darwin
import CSafeFiles
import SessionCore

enum LocalVaultError: Error, LocalizedError {
    case locked, invalidFile, wrongPassword, notMigrated, conflict, verification, missingKey
    var errorDescription: String? {
        switch self {
        case .locked: toolText("凭据库已锁定。请重新启动 Docklark，并在启动时输入主密码。", "The credential vault is locked. Restart Docklark and enter your master password at startup.")
        case .invalidFile: toolText("凭据库损坏或版本不受支持，原文件已保留。", "The vault is damaged or unsupported. The original file is preserved.")
        case .wrongPassword: toolText("主密码错误或加密文件校验失败。", "Incorrect master password or vault authentication failed.")
        case .notMigrated: toolText("请使用 0.2.134 迁移版，或导入完整加密备份。若需设置或输入主密码，请在启动 Docklark 时操作。原文件已保留。", "Use the 0.2.134 migration release or import a full encrypted backup. Set or enter your master password at Docklark startup if needed. The original files are preserved.")
        case .conflict: toolText("凭据已存在或数据发生冲突，未覆盖原数据。", "Credential conflict. Existing data was not overwritten.")
        case .verification: toolText("凭据保存后核验失败，请保留原文件并重试。", "Credential read-back verification failed. Preserve the original files and retry.")
        case .missingKey: toolText("私钥尚未导入凭据库，请重新导入私钥。", "Import this private key into the credential vault first.")
        }
    }
}

struct VaultPrivateKey: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var data: Data
    var publicKey: String
    var passphrase: String
    var sourcePaths: Set<String> = []
    func validate() throws {
        guard !data.isEmpty, data.count <= 1024 * 1024, publicKey.utf8.count <= 65536,
              !publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              passphrase.utf8.count <= 1022, !passphrase.contains("\n"), !passphrase.contains("\r"), !passphrase.contains("\0") else {
            throw LocalVaultError.invalidFile
        }
    }
}

struct LocalVaultPayload: Codable, Equatable, Sendable {
    var version = 1
    // Retained in the encrypted v1 schema to recognize existing and unfinished migration files.
    var migrationComplete = false
    var sshCopied = false
    var aiCopied = false
    var passwords: [String: String] = [:]
    var ai: [String: Data] = [:]
    var keys: [String: VaultPrivateKey] = [:]
    // An encrypted journal is retained until every participating configuration is committed.
    var pendingImport: VaultImportJournal?
    func validate() throws {
        guard version == 1, passwords.count <= 65536, ai.count <= 4096, keys.count <= 4096,
              passwords.allSatisfy({ !$0.key.isEmpty && (try? SSHPasswordPolicy.validate($0.value)) != nil }),
              ai.allSatisfy({ AISecretPolicy.validAccount($0.key) && $0.value.count <= 256 * 1024 }),
              ai[AISecretPolicy.historyAccount].map({ $0.count == 32 }) != false,
              keys.allSatisfy({ $0.key == $0.value.id.uuidString }),
              !migrationComplete || (sshCopied && aiCopied) else { throw LocalVaultError.invalidFile }
        try keys.values.forEach { try $0.validate() }
    }
}

struct VaultImportJournal: Codable, Equatable, Sendable {
    let catalogBefore: Data
    let catalogAfter: Data
    let aiBefore: Data?
    let aiAfter: Data?
    let insertedPasswordAccounts: Set<String>
    let insertedAIAccounts: Set<String>
    let insertedKeyIDs: Set<String>
}

/// Versioned envelope: a password-derived KEK protects a random DEK. Only ciphertext reaches disk.
enum LocalVaultCipher {
    static let magic = Data("Docklark.local-vault\0".utf8)
    static let maximumBytes = 64 * 1024 * 1024
    static let rounds: UInt32 = 600_000
    struct Envelope {
        var salt: Data
        var wrappedKey: Data
        var payload: Data
        var header: Data { magic + Data([1]) + salt }
        func encoded() -> Data { header + wrappedKey + payload }
    }
    static func random(_ count: Int) throws -> Data {
        var data = Data(count: count)
        guard data.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }) == errSecSuccess else { throw LocalVaultError.verification }
        return data
    }
    static func derive(_ password: String, salt: Data) throws -> SymmetricKey {
        try EncryptedConnectionArchive.deriveKey(passphrase: password, salt: salt)
    }
    static func parse(_ data: Data) throws -> Envelope {
        let offset = magic.count + 1 + 16
        guard data.count <= maximumBytes, data.count >= offset + 60 + 28,
              data.starts(with: magic), data[magic.count] == 1 else { throw LocalVaultError.invalidFile }
        return Envelope(salt: Data(data[(magic.count + 1)..<offset]), wrappedKey: Data(data[offset..<(offset + 60)]), payload: Data(data[(offset + 60)...]))
    }
    static func create(_ payload: LocalVaultPayload, password: String) throws -> (Envelope, SymmetricKey) {
        guard !password.isEmpty else { throw ConnectionBackupError.emptyPassphrase }
        let salt = try random(16), key = SymmetricKey(data: try random(32))
        var envelope = Envelope(salt: salt, wrappedKey: Data(), payload: Data())
        envelope.wrappedKey = try AES.GCM.seal(key.withUnsafeBytes { Data($0) }, using: derive(password, salt: salt), authenticating: envelope.header).combined!
        envelope.payload = try encrypt(payload, key: key, header: envelope.header)
        return (envelope, key)
    }
    static func encrypt(_ payload: LocalVaultPayload, key: SymmetricKey, header: Data) throws -> Data {
        try payload.validate()
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let plaintext = try encoder.encode(payload)
        guard plaintext.count <= maximumBytes - 256 else { throw ConnectionBackupError.tooLarge }
        return try AES.GCM.seal(plaintext, using: key, authenticating: header).combined!
    }
    static func decrypt(_ envelope: Envelope, key: SymmetricKey) throws -> LocalVaultPayload {
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: envelope.payload), using: key, authenticating: envelope.header)
        let payload = try PropertyListDecoder().decode(LocalVaultPayload.self, from: data)
        try payload.validate(); return payload
    }
    static func open(_ data: Data, password: String) throws -> (Envelope, SymmetricKey, LocalVaultPayload) {
        let envelope = try parse(data)
        do {
            let rawKey = try AES.GCM.open(AES.GCM.SealedBox(combined: envelope.wrappedKey), using: derive(password, salt: envelope.salt), authenticating: envelope.header)
            guard rawKey.count == 32 else { throw LocalVaultError.invalidFile }
            let key = SymmetricKey(data: rawKey)
            return (envelope, key, try decrypt(envelope, key: key))
        } catch { throw LocalVaultError.wrongPassword }
    }
}

enum VaultFileIO {
    static func read(_ url: URL) throws -> Data { try SSHKeyLibrary.readRegularFile(url, maximumBytes: LocalVaultCipher.maximumBytes) }
    static func write(_ data: Data, to url: URL, create: Bool = false) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dir = xs_open_directory(parent.path)
        guard dir >= 0 else { throw LocalVaultError.invalidFile }
        defer { close(dir) }
        var parentStat = stat()
        guard fstat(dir, &parentStat) == 0, parentStat.st_uid == getuid(), fchmod(dir, 0o700) == 0 else { throw LocalVaultError.invalidFile }
        var st = stat()
        if fstatat(dir, url.lastPathComponent, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            guard !create, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid() else { throw LocalVaultError.conflict }
        } else if errno != ENOENT { throw LocalVaultError.invalidFile }
        let name = ".vault-" + UUID().uuidString, fd = xs_create_at(dir, name)
        guard fd >= 0 else { throw LocalVaultError.verification }
        defer { _ = xs_unlink_at(dir, name) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard fchmod(fd, 0o600) == 0 else { throw LocalVaultError.verification }
        try file.write(contentsOf: data); try file.synchronize(); try file.close()
        if create {
            guard xs_publish_at(dir, name, url.lastPathComponent) == 0 else { throw LocalVaultError.conflict }
        } else {
            guard renameat(dir, name, dir, url.lastPathComponent) == 0 else { throw LocalVaultError.verification }
        }
        _ = fsync(dir)
    }
}

/// Both async clients and the portable synchronous key-library adapter use this one serial queue.
final class LocalCredentialVault: @unchecked Sendable {
    static let shared = LocalCredentialVault(url: DocklarkDataPaths.standard.catalog.deletingLastPathComponent().appendingPathComponent("Secrets/vault.bin"))
    let url: URL
    private let queue = DispatchQueue(label: "com.docklark.local-credentials", qos: .userInitiated)
    private var envelope: LocalVaultCipher.Envelope?
    private var key: SymmetricKey?
    private var payload: LocalVaultPayload?
    init(url: URL) { self.url = url }
    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
    var isUnlocked: Bool { queue.sync { key != nil && payload != nil } }
    func perform<T: Sendable>(_ body: @escaping @Sendable (LocalCredentialVault) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self) }) }
        }
    }
    func create(password: String, completed: Bool = true) async throws {
        try await perform { vault in
            guard !vault.exists else { throw LocalVaultError.conflict }
            var payload = LocalVaultPayload(); payload.migrationComplete = completed; payload.sshCopied = completed; payload.aiCopied = completed
            let (envelope, key) = try LocalVaultCipher.create(payload, password: password)
            try VaultFileIO.write(envelope.encoded(), to: vault.url, create: true)
            let (_, _, checked) = try LocalVaultCipher.open(VaultFileIO.read(vault.url), password: password)
            guard checked == payload else { throw LocalVaultError.verification }
            vault.envelope = envelope; vault.key = key; vault.payload = payload
        }
    }
    func unlock(password: String) async throws {
        try await perform { vault in
            let (envelope, key, payload) = try LocalVaultCipher.open(VaultFileIO.read(vault.url), password: password)
            vault.envelope = envelope; vault.key = key; vault.payload = payload
        }
    }
    func lock() { queue.sync { key = nil; payload = nil; envelope = nil } }
    func verify() async throws {
        try await perform { vault in
            let payload = try vault.checked(requireComplete: true)
            guard let key = vault.key, let envelope = vault.envelope,
                  try VaultFileIO.read(vault.url) == envelope.encoded(),
                  try LocalVaultCipher.decrypt(envelope, key: key) == payload else { throw LocalVaultError.verification }
        }
    }
    func snapshotSync(requireComplete: Bool = true) throws -> LocalVaultPayload {
        try queue.sync { try checked(requireComplete: requireComplete) }
    }
    private func checked(requireComplete: Bool) throws -> LocalVaultPayload {
        guard let payload, key != nil else { throw LocalVaultError.locked }
        guard !requireComplete || payload.migrationComplete else { throw LocalVaultError.notMigrated }
        return payload
    }
    func updateSync(requireComplete: Bool = true, _ body: (inout LocalVaultPayload) throws -> Void) throws {
        try queue.sync {
            var next = try checked(requireComplete: requireComplete)
            guard !requireComplete || next.pendingImport == nil else { throw LocalVaultError.conflict }
            try body(&next); try commit(next)
        }
    }
    func snapshot(requireComplete: Bool = true) async throws -> LocalVaultPayload {
        try await perform { try $0.checked(requireComplete: requireComplete) }
    }
    func update(requireComplete: Bool = true, allowPendingImport: Bool = false, _ body: @escaping @Sendable (inout LocalVaultPayload) throws -> Void) async throws {
        try await perform { vault in
            var next = try vault.checked(requireComplete: requireComplete)
            guard !requireComplete || next.pendingImport == nil || allowPendingImport else { throw LocalVaultError.conflict }
            try body(&next); try vault.commit(next)
        }
    }
    private func commit(_ next: LocalVaultPayload) throws {
        guard var envelope, let key else { throw LocalVaultError.locked }
        do {
            // Detect external replacement/deletion instead of overwriting an unknown vault.
            guard try VaultFileIO.read(url) == envelope.encoded() else { throw LocalVaultError.conflict }
            envelope.payload = try LocalVaultCipher.encrypt(next, key: key, header: envelope.header)
            try VaultFileIO.write(envelope.encoded(), to: url)
            guard try LocalVaultCipher.decrypt(LocalVaultCipher.parse(VaultFileIO.read(url)), key: key) == next else { throw LocalVaultError.verification }
            self.envelope = envelope; payload = next
        } catch { self.key = nil; payload = nil; self.envelope = nil; throw error }
    }
    func changePassword(_ password: String) async throws {
        try await perform { vault in
            guard !password.isEmpty else { throw ConnectionBackupError.emptyPassphrase }
            let payload = try vault.checked(requireComplete: true)
            guard payload.pendingImport == nil else { throw LocalVaultError.conflict }
            guard var envelope = vault.envelope, let key = vault.key,
                  try VaultFileIO.read(vault.url) == envelope.encoded() else { throw LocalVaultError.conflict }
            envelope.wrappedKey = try AES.GCM.seal(key.withUnsafeBytes { Data($0) }, using: LocalVaultCipher.derive(password, salt: envelope.salt), authenticating: envelope.header).combined!
            try VaultFileIO.write(envelope.encoded(), to: vault.url)
            let (_, _, check) = try LocalVaultCipher.open(VaultFileIO.read(vault.url), password: password)
            guard check == payload else { vault.key = nil; vault.payload = nil; throw LocalVaultError.verification }
            vault.envelope = envelope; vault.key = key
        }
    }
}

@MainActor
final class LocalPasswords: PasswordVault {
    static let shared = LocalPasswords(vault: .shared)
    let vault: LocalCredentialVault
    init(vault: LocalCredentialVault) { self.vault = vault }
    private func ready() async throws {
        try Task.checkCancellation()
        if vault === LocalCredentialVault.shared { try await LocalVaultController.shared.ensureUnlocked() }
        try Task.checkCancellation()
    }
    func password(account: String) async throws -> String? { try await ready(); return try await vault.snapshot().passwords[account] }
    func save(_ password: String, account: String) async throws {
        try SSHPasswordPolicy.validate(password); try await ready()
        try await vault.update { $0.passwords[account] = password }
    }
    func remove(account: String) async throws { try await ready(); try await vault.update { $0.passwords.removeValue(forKey: account) } }
    func insertPasswords(_ passwords: [String: String]) async throws -> PasswordVaultInsertion {
        try await ready()
        try await vault.update { next in
            guard passwords.keys.allSatisfy({ next.passwords[$0] == nil }) else { throw LocalVaultError.conflict }
            next.passwords.merge(passwords) { _, new in new }
        }
        return PasswordVaultInsertion(passwords: passwords)
    }
    func rollbackInsertion(_ insertion: PasswordVaultInsertion) async throws {
        try await vault.update { next in
            guard insertion.passwords.allSatisfy({ next.passwords[$0.key] == $0.value }) else { throw LocalVaultError.conflict }
            insertion.passwords.keys.forEach { next.passwords.removeValue(forKey: $0) }
        }
    }
}

actor LocalAISecrets: AISecretVault {
    static let shared = LocalAISecrets(vault: .shared)
    let vault: LocalCredentialVault
    init(vault: LocalCredentialVault) { self.vault = vault }
    private func ready() async throws {
        try Task.checkCancellation()
        if vault === LocalCredentialVault.shared { try await LocalVaultController.shared.ensureUnlocked() }
        try Task.checkCancellation()
    }
    func read(_ account: String) async throws -> Data? { try await ready(); return try await vault.snapshot().ai[account] }
    func write(_ data: Data, account: String) async throws { try await ready(); try await vault.update { $0.ai[account] = data } }
    func remove(_ account: String) async throws { try await ready(); try await vault.update { $0.ai.removeValue(forKey: account) } }
    func historyKey() async throws -> Data {
        try await ready()
        return try await storedHistoryKey()
    }
    private func storedHistoryKey() async throws -> Data {
        if let data = try await vault.snapshot().ai[AISecretPolicy.historyAccount] { return data }
        let key = try LocalVaultCipher.random(32)
        try await vault.update { if $0.ai[AISecretPolicy.historyAccount] == nil { $0.ai[AISecretPolicy.historyAccount] = key } }
        return try await vault.snapshot().ai[AISecretPolicy.historyAccount]!
    }
    func historyKeyForPersistence() async throws -> Data {
        _ = try await vault.snapshot()
        return try await storedHistoryKey()
    }
}
